import Foundation
import JanusHostCore
import SwiftUI

/// Pure declarative SwiftUI `LSUIElement` host application.
/// Zero hand-written `NSWindow`, `NSHostingView`, or `NSApplicationDelegate` chrome.
@main
struct JanusHostApp: App {
    private let runtime: JanusHostRuntime?
    private let startupError: String?
    @StateObject private var updaterController: JanusUpdaterController

    init() {
        let options = DaemonOptions.parse(arguments: CommandLine.arguments)
        if let agentAction = options.agentAction {
            AgentServiceManager.runAndExit(action: agentAction)
        }
        if options.daemonOnly {
            RuntimeFactory.runDaemonAndExit(options: options)
        }
        _updaterController = StateObject(wrappedValue: JanusUpdaterController())
        do {
            let built = try RuntimeFactory.buildRuntime(options: options)
            try built.start()
            self.runtime = built
            self.startupError = nil
        } catch {
            self.runtime = nil
            self.startupError = String(describing: error)
        }
    }

    var body: some Scene {
        Window("Janus Host", id: "janus-host-status") {
            SettingsView(
                runtime: runtime,
                startupError: startupError,
                updaterController: updaterController
            )
        }
        .defaultSize(width: 520, height: 540)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    updaterController.checkForUpdates()
                }
                .disabled(!updaterController.canCheckForUpdates)
            }
        }

        Settings {
            SettingsView(
                runtime: runtime,
                startupError: startupError,
                updaterController: updaterController
            )
        }
    }
}
