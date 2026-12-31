import Foundation
import JanusHostCore
import SwiftUI

/// Pure declarative SwiftUI `LSUIElement` host application.
/// Zero hand-written `NSWindow`, `NSHostingView`, or `NSApplicationDelegate` chrome.
@main
struct JanusHostApp: App {
    private let runtime: JanusHostRuntime?
    private let startupError: String?

    init() {
        let options = DaemonOptions.parse(arguments: CommandLine.arguments)
        if let agentAction = options.agentAction {
            AgentServiceManager.runAndExit(action: agentAction)
        }
        if options.daemonOnly {
            RuntimeFactory.runDaemonAndExit(options: options)
        }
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
            SettingsView(runtime: runtime, startupError: startupError)
        }
        .defaultSize(width: 520, height: 480)

        Settings {
            SettingsView(runtime: runtime, startupError: startupError)
        }
    }
}
