import AppKit
import Foundation
import QuickScreenSystem

@MainActor
public final class QuickScreenAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    public weak var container: AppContainer?

    public func applicationDidBecomeActive(_ notification: Notification) {
        container?.refreshPermissions()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        applyBundledApplicationIcon()
        container?.applyActivationPolicy()
        attachCloseInterceptionToMainWindow()
    }

    public func applyBundledApplicationIcon() {
        let configured = (Bundle.main.object(forInfoDictionaryKey: "CFBundleIconFile") as? String) ?? "QuickScreenIcon"
        let baseName = (configured as NSString).deletingPathExtension
        for name in [baseName, "QuickScreenIcon", "AppIcon"] where !name.isEmpty {
            if let iconURL = Bundle.main.url(forResource: name, withExtension: "icns"),
               let iconImage = NSImage(contentsOf: iconURL) {
                NSApp.applicationIconImage = iconImage
                NSApp.dockTile.display()
                return
            }
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Keep running in the menu bar when the main window is closed (Cmd+W / red close button)
        false
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            container?.openMainWindow()
        }
        return true
    }

    public func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Hide instead of destroying so casting & Bonjour scanning stay resident in MenuBarExtra
        sender.orderOut(nil)
        return false
    }

    public func applicationWillTerminate(_ notification: Notification) {
        container?.updates.finish()
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        container?.sender.cancel()
        guard let container,
              container.castController.state != .idle || container.receiver.needsShutdown else {
            return .terminateNow
        }

        // Cleanly tear down virtual display, audio tap, and BYE packet asynchronously
        // without deadlocking MainActor, guarded by a 1.5s watchdog fallback.
        Task { @MainActor in
            var replied = false
            let replyOnce: @MainActor () -> Void = {
                guard !replied else { return }
                replied = true
                sender.reply(toApplicationShouldTerminate: true)
            }

            let watchdog = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1500))
                replyOnce()
            }

            await container.receiver.shutdown()
            await container.disconnect()
            watchdog.cancel()
            replyOnce()
        }

        return .terminateLater
    }

    // The receiver has the same title, but owns its delegate for full-screen transitions.
    static var mainWindow: NSWindow? {
        guard let windows = NSApp?.windows else { return nil }
        return windows.first { $0.identifier?.rawValue == "main" }
            ?? windows.first { $0.title == "QuickScreen" && !($0.delegate is ReceiverWindow) }
    }

    public func attachCloseInterceptionToMainWindow() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            Self.mainWindow?.delegate = self
        }
    }
}
