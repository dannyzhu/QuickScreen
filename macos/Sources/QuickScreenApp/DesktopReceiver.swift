import AppKit
import Observation
import QuickScreenSystem

@MainActor @Observable
final class DesktopReceiver {
    private(set) var enabled = false
    private(set) var changing = false
    private(set) var settingsOpen = false
    var needsShutdown: Bool { changing || enabled || settingsOpen }
    private(set) var status = "已关闭"
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var sending = false

    /// Serialize even a lock event arriving while startup is in flight.
    private func enqueue(_ action: String, completion: @escaping @MainActor (String) -> Void) {
        let previous = pending
        pending = Task {
            await previous?.value
            let response = await Task.detached { QualityBridge.server(action) }.value
            completion(response)
        }
    }

    func toggle() {
        guard !changing else { return }
        if enabled { stop(); return }
        changing = true
        enqueue(sending ? "busy" : "idle") { _ in }
        enqueue("start") { [weak self] result in
            guard let self else { return }
            self.enabled = result.hasPrefix("运行中")
            self.status = result
            self.changing = false
            if self.enabled {
                self.enqueue(self.sending ? "busy" : "idle") { [weak self] in self?.status = $0 }
            }
        }
    }

    private func stop() {
        changing = true
        enqueue("stop") { [weak self] result in
            self?.enabled = false
            self?.settingsOpen = false
            self?.changing = false
            self?.status = result
        }
    }

    func shutdown() async {
        if needsShutdown { stop() }
        await pending?.value
    }

    func refresh() {
        guard enabled, !changing else { return }
        enqueue("status") { [weak self] result in
            self?.status = result
            self?.enabled = result.hasPrefix("运行中")
        }
    }

    func prepareToSend() async {
        setSending(true)
        await pending?.value
    }

    func setSending(_ active: Bool) {
        guard sending != active else { return }
        sending = active
        if enabled {
            enqueue(active ? "busy" : "idle") { [weak self] result in
                self?.status = result
                self?.enabled = result.hasPrefix("运行中")
            }
        }
    }

    func settings() {
        guard !changing else { return }
        settingsOpen = true
        enqueue("settings") { [weak self] result in
            guard let url = URL(string: result), url.scheme == "http", url.host == "127.0.0.1",
                  url.port != nil, url.user == nil, url.password == nil, NSWorkspace.shared.open(url) else {
                self?.status = "无法打开本机设置，请检查接收服务。"
                return
            }
        }
    }
}
