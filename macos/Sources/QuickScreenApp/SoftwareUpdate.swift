import CryptoKit
import SwiftUI

struct MacPackage: Decodable, Sendable {
    static let feed = URL(string: "https://github.com/dannyzhu/QuickScreen/releases/latest/download/updates.json")!
    static let trustedKey = "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEI8Zzl0fHllkSyr7RBDINKGsNwnuFerGQPptNHfqyijpnld6YaCzVe63eji6GykMBpbSiYC8vYl8MC+bYbnh2+Q=="
    let version: String
    let size: Int
    let sha256: String
    let url: URL

    private struct Catalog: Decodable {
        let schema: Int
        let packages: [String: MacPackage]
    }

    static func parse(_ data: Data, key: String = trustedKey) throws -> MacPackage {
        let decoder = JSONDecoder()
        let envelope = try decoder.decode([String:String].self, from: data)
        guard let payload = envelope["payload"]?.data(using: .utf8),
              let signature = Data(base64Encoded: envelope["signature"] ?? ""),
              let der = Data(base64Encoded: key),
              try P256.Signing.PublicKey(derRepresentation: der).isValidSignature(
                  P256.Signing.ECDSASignature(derRepresentation: signature), for: payload)
        else { throw URLError(.cannotDecodeContentData) }
        let catalog = try decoder.decode(Catalog.self, from: payload)
        guard catalog.schema == 1, let item = catalog.packages["macos"],
              (1...536870912).contains(item.size), item.sha256.count == 64,
              item.url.scheme == "https", item.url.host != nil, item.url.pathExtension == "dmg"
        else { throw URLError(.badServerResponse) }
        return item
    }

    func newer(than current: String) throws -> Bool {
        func components(_ value: String) throws -> [Int] {
            let parts = value.components(separatedBy: ".")
            guard parts.count == 3 else { throw URLError(.badServerResponse) }
            return try parts.map {
                guard let n = Int($0), (0...999999).contains(n), String(n) == $0
                else { throw URLError(.badServerResponse) }
                return n
            }
        }
        return try components(current).lexicographicallyPrecedes(components(version))
    }

    func verify(_ data: Data) throws {
        guard data.count == size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256
        else { throw URLError(.cannotDecodeContentData) }
    }

    static func fetch(_ url: URL, limit: Int) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https",
              response.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return data
    }

    private func run(_ tool: String, _ args: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }

    func validate(_ app: URL) throws {
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", "-R=anchor apple generic and identifier \"com.quickscreen.macos\" and certificate leaf[subject.OU] = \"PS7PJY4CYN\"", app.path])
        guard Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version
        else { throw CocoaError(.fileReadCorruptFile) }
    }

    func replace(_ target: URL, with staged: URL) throws {
        try validate(staged)
        _ = try FileManager.default.replaceItemAt(target, withItemAt: staged, options: .usingNewMetadataOnly)
    }

    func stage(_ data: Data, for target: URL) throws -> URL {
        try verify(data)
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let mount = temp.appendingPathComponent("volume")
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        let dmg = temp.appendingPathComponent("QuickScreen.dmg")
        defer { try? fm.removeItem(at: dmg) }
        try data.write(to: dmg)
        try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-mountpoint", mount.path, dmg.path])
        defer {
            if (try? run("/usr/bin/hdiutil", ["detach", mount.path])) != nil {
                try? fm.removeItem(at: temp)
            }
        }
        let dir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
        let candidate = dir.appendingPathComponent("QuickScreen.app")
        do {
            try run("/usr/bin/ditto", [mount.appendingPathComponent("QuickScreen.app").path, candidate.path])
            try validate(candidate)
            return candidate
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }
}

@MainActor @Observable
final class SoftwareUpdate {
    var presented = false
    var automatic = UserDefaults.standard.object(forKey: "updates.check") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automatic, forKey: "updates.check") }
    }
    var installOnQuit = UserDefaults.standard.bool(forKey: "updates.install") {
        didSet { UserDefaults.standard.set(installOnQuit, forKey: "updates.install") }
    }
    let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    var status = "可手动检查正式版本。"
    var working = false
    var available: MacPackage?
    var staged: URL?
    private var polling = false
    private var retryDownload = Date.distantPast
    private var manual = false
    private var release: Bool { Bundle.main.bundleIdentifier == "com.quickscreen.macos" }

    func start(_ container: AppContainer) {
        guard !polling, release else { return }
        polling = true
        if UserDefaults.standard.bool(forKey: "updates.pending") {
            UserDefaults.standard.set(0, forKey: "updates.next")
        }
        if UserDefaults.standard.bool(forKey: "updates.failed") {
            status = "上次安装未完成，请确认已移到“应用程序”且有写入权限。"
            UserDefaults.standard.removeObject(forKey: "updates.failed")
        }
        Task { [weak container] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard let container else { return }
                if automatic && !working && !container.updateBusy && staged == nil {
                    let remaining = UserDefaults.standard.double(forKey: "updates.next") - Date.now.timeIntervalSince1970
                    if remaining <= 0 || remaining > 86400 { await check() }
                    if installOnQuit && automatic && available != nil && !container.updateBusy && Date.now >= retryDownload {
                        await download()
                    }
                }
                do { try await Task.sleep(for: .seconds(590)) } catch { return }
            }
        }
    }

    func check() async {
        guard !working, staged == nil else { return }
        working = true
        defer { working = false }
        status = "正在检查更新…"
        available = nil
        do {
            let item = try await MacPackage.parse(MacPackage.fetch(MacPackage.feed, limit: 65536))
            if try item.newer(than: current) { available = item }
            status = available == nil ? "已是最新版本" : "发现新版本 v\(item.version)"
            UserDefaults.standard.set(available != nil, forKey: "updates.pending")
            UserDefaults.standard.set(Date.now.timeIntervalSince1970 + 86400, forKey: "updates.next")
        } catch {
            status = "无法获取或验证更新，请稍后重试。"
            UserDefaults.standard.set(false, forKey: "updates.pending")
            UserDefaults.standard.set(Date.now.timeIntervalSince1970 + 3600, forKey: "updates.next")
        }
    }

    func download() async {
        guard let item = available, !working, staged == nil else { return }
        guard release else { status = "开发版不覆盖正式版，请使用正式版更新。"; return }
        working = true
        defer { working = false }
        status = "正在下载并验证 v\(item.version)…"
        do {
            let target = Bundle.main.bundleURL
            staged = try await Task.detached(priority: .utility) {
                let data = try await MacPackage.fetch(item.url, limit: item.size)
                return try item.stage(data, for: target)
            }.value
            status = "v\(item.version) 已就绪"
        } catch {
            retryDownload = Date.now.addingTimeInterval(3600)
            status = "下载或校验失败，请检查网络和应用目录权限后重试。"
        }
    }

    func install(_ container: AppContainer) {
        guard !container.updateBusy, staged != nil else { return }
        manual = true
        NSApp.terminate(nil)
    }

    func finish() {
        guard let staged, let item = available else { return }
        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
        guard manual || (automatic && installOnQuit) else { return }
        do {
            let target = Bundle.main.bundleURL
            try item.replace(target, with: staged)
            UserDefaults.standard.set(false, forKey: "updates.pending")
            if manual {
                let launcher = Process()
                launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                launcher.arguments = ["-n", target.path]
                try launcher.run()
            }
        } catch {
            UserDefaults.standard.set(0, forKey: "updates.next")
            UserDefaults.standard.set(true, forKey: "updates.failed")
        }
    }
}

extension AppContainer {
    var updateBusy: Bool {
        castController.state != .idle || receiver.session.service.connected || !receiver.session.source.isEmpty
    }
}

struct UpdateSheet: View {
    @Bindable var model: SoftwareUpdate
    let container: AppContainer
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("软件更新").font(.title2.bold())
                Spacer()
                OpenSourceButton()
                Link("获取源码", destination: URL(string: "https://github.com/dannyzhu/QuickScreen/releases")!)
            }
            Text("QuickScreen v\(model.current) · \(model.status)")
            Toggle("每天自动检查更新并提醒", isOn: $model.automatic)
            Toggle("空闲时下载，退出 QuickScreen 时自动安装", isOn: $model.installOnQuit)
                .disabled(!model.automatic)
            if container.updateBusy {
                Text("投屏结束后即可安装。").foregroundStyle(.secondary)
            }
            HStack {
                Button("检查更新") { Task { await model.check() } }.disabled(model.working || model.staged != nil)
                if model.available != nil {
                    if model.staged != nil {
                        Button("安装并重新启动") { model.install(container) }.disabled(container.updateBusy)
                    } else {
                        Button("下载更新") { Task { await model.download() } }.disabled(model.working || container.updateBusy)
                    }
                }
                Spacer()
                Button("关闭") { model.presented = false }.keyboardShortcut(.cancelAction)
            }
        }.padding(24).frame(width: 460)
    }
}

struct OpenSourceButton: View {
    var body: some View {
        Button("开源许可…") {
            let file = Bundle.main.url(forResource: "OpenSource", withExtension: "txt")
            NSWorkspace.shared.open(file ?? URL(string: "https://github.com/dannyzhu/QuickScreen/blob/main/LICENSE")!)
        }
    }
}
