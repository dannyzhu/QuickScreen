import AppKit
import Observation
import QuickScreenKit
import QuickScreenSystem
import UniformTypeIdentifiers

@MainActor @Observable
final class DesktopReceiver {
    let session: MacReceivingSession
    private let directory: URL
    private(set) var settingsOpen = false
    private var lastError: String?
    private(set) var errorMessage: String? {
        get {
            lastError ?? (session.service.standbySaveFailed
                ? "待机画面已关闭，但未能保存设置。请检查文件权限。" : nil)
        }
        set { lastError = newValue }
    }
    var enabled: Bool { session.enabled }
    var requested: Bool {
        get { enabled || session.paused || session.waitingForNetwork }
        set {
            guard newValue != requested else { return }
            errorMessage = nil
            if !newValue {
                session.stop()
                settingsOpen = false
                return
            }
            do { try session.start() }
            catch CocoaError.fileReadCorruptFile { errorMessage = Self.corruptSettings }
            catch { errorMessage = "无法开启接收，请检查局域网、网络权限和端口占用。" }
        }
    }

    var needsShutdown: Bool { requested || settingsOpen }
    private static let corruptSettings = "配置损坏，请在浏览器中检查并重新保存设置。"
    var status: String { session.service.configurationInvalid ? Self.corruptSettings : errorMessage ?? session.status }

    static func address(_ endpoint: DiscoveredDevice) -> String {
        "\(endpoint.host):\(endpoint.port)"
    }

    var showStandby: Bool {
        get { session.service.settings.showStandby }
        set { saveDisplay(\.showStandby, newValue) }
    }

    var preferredDisplayMode: MacReceiver.DisplayMode {
        get { enabled ? session.display.presentation : session.service.settings.preferredDisplayMode }
        set {
            // A double-click or playback menu can override the saved mode for this session.
            if newValue == session.service.settings.preferredDisplayMode {
                session.applyPreferredDisplayMode()
            } else {
                saveDisplay(\.preferredDisplayMode, newValue)
            }
        }
    }

    var outputScreen: String {
        get { session.service.settings.outputScreen }
        set { saveDisplay(\.outputScreen, newValue) }
    }

    var allowDisplaySelection: Bool {
        get { session.service.settings.allowDisplaySelection }
        set { saveDisplay(\.allowDisplaySelection, newValue) }
    }

    var alwaysOnTop: Bool {
        get { session.service.settings.alwaysOnTop }
        set { saveDisplay(\.alwaysOnTop, newValue) }
    }

    var debug: Bool {
        get { session.service.settings.debug }
        set { saveDisplay(\.debug, newValue) }
    }

    private func saveDisplay<Value: Equatable>(_ key: WritableKeyPath<MacReceiver.Settings, Value>, _ value: Value) {
        let service = session.service
        guard !service.configurationInvalid else {
            errorMessage = Self.corruptSettings
            return
        }
        // Start with the latest settings, including any updates from the Web UI.
        var next = service.settings
        guard next[keyPath: key] != value else { return }
        next[keyPath: key] = value
        do {
            try service.save(next)
            errorMessage = nil
        } catch {
            errorMessage = "显示设置保存失败，请检查文件权限后重试。"
        }
    }

    init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("QuickScreen/Receiver")) {
        session = MacReceivingSession(directory: directory)
        self.directory = directory
        session.wallpaper = restoredAsset("wallpaper")
        session.nativeLogo = restoredAsset("logo")
    }

    private func restoredAsset(_ name: String) -> URL? {
        let bookmark = directory.appendingPathComponent(name + ".bookmark")
        var stale = false
        if let data = try? Data(contentsOf: bookmark),
           let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting],
                              bookmarkDataIsStale: &stale) {
            return url
        }
        return nil
    }

    func shutdown() async {
        session.stop()
        settingsOpen = false
    }

    func sleep() {
        session.pauseForLock()
        settingsOpen = false
    }

    func wake() {
        do { try session.resumeAfterLock() }
        catch { errorMessage = "接收未恢复，请重新开启。" }
    }

    func refresh() {
        errorMessage = nil
        session.refresh()
    }

    func prepareToSend() async -> Bool {
        if session.service.connected || !session.source.isEmpty {
            let alert = NSAlert()
            alert.messageText = "结束当前接收并开始发送？"
            alert.informativeText = "发送期间将暂停接收其他设备的投屏。"
            alert.addButton(withTitle: "结束接收并发送")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
        }
        setSending(true)
        return true
    }

    func setSending(_ active: Bool) { session.setSending(active) }

    func settings() {
        Task {
            do {
                let url = try await session.service.settingsURL()
                settingsOpen = true
                guard NSWorkspace.shared.open(url) else { throw URLError(.cannotOpenFile) }
                errorMessage = nil
            } catch { errorMessage = "本机设置打开失败，请重试。" }
        }
    }

    func chooseAsset(logo: Bool = false) {
        let bookmark = directory.appendingPathComponent(logo ? "logo.bookmark" : "wallpaper.bookmark")
        let panel = NSOpenPanel()
        panel.title = logo ? "选择待机标志" : "选择待机图片或轮播文件夹"
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = !logo
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data = try url.bookmarkData(options: .minimalBookmark)
            try FileManager.default.createDirectory(at: bookmark.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: bookmark, options: .atomic)
            if logo { session.nativeLogo = url } else { session.wallpaper = url }
        } catch { errorMessage = "未能保存待机素材，请检查文件权限。" }
    }

    func clearAsset(logo: Bool = false) {
        let bookmark = directory.appendingPathComponent(logo ? "logo.bookmark" : "wallpaper.bookmark")
        do {
            try FileManager.default.removeItem(at: bookmark)
            if logo { session.nativeLogo = nil } else { session.wallpaper = nil }
        } catch { errorMessage = "无法移除待机素材配置。" }
    }

    func grantRemote() {
        do { _ = try session.remote.issue(for: session) }
        catch { errorMessage = "请在投屏期间通过可信的局域网开启遥控器。" }
    }
}
