import QuickScreenKit
import SwiftUI

@main
struct QuickScreenApp: App {
    @NSApplicationDelegateAdaptor(QuickScreenAppDelegate.self) private var appDelegate
    @State private var container = AppContainer()

    var body: some Scene {
        Window("QuickScreen", id: "main") {
            MainWindowView(container: container)
                .onAppear {
                    appDelegate.container = container
                    appDelegate.attachCloseInterceptionToMainWindow()
                }
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            MenuBarPopoverView(container: container)
                .onAppear {
                    appDelegate.container = container
                }
        } label: {
            Image(systemName: menuBarSymbolName)
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarSymbolName: String {
        switch container.castController.state {
        case .streaming:
            return "tv.inset.filled"
        case .reconnectingGrace:
            return "exclamationmark.triangle"
        default:
            return "airplayvideo"
        }
    }
}
