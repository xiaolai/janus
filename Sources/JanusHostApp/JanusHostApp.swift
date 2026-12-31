import AppKit
import Darwin
import Foundation
import JanusHostCore
import SwiftUI

@MainActor
final class HostLifecycleController {
    private var termSource: DispatchSourceSignal?

    init(runtime: JanusHostRuntime?) {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            runtime?.stop()
            if NSApp != nil {
                NSApp.terminate(nil)
            } else {
                Darwin.exit(0)
            }
        }
        source.resume()
        self.termSource = source

        _ = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            runtime?.stop()
        }
    }

    deinit {
        termSource?.cancel()
    }
}

/// Pure declarative SwiftUI `LSUIElement` host application.
/// Zero hand-written `NSWindow`, `NSHostingView`, or `NSApplicationDelegate` chrome.
@main
struct JanusHostApp: App {
    private let runtime: JanusHostRuntime?
    private let startupError: String?
    private let options: DaemonOptions
    private let lifecycleController: HostLifecycleController
    @StateObject private var updaterController: JanusUpdaterController
    @StateObject private var uiModel: HostUIModel

    init() {
        let parsedOptions = DaemonOptions.parse(arguments: CommandLine.arguments)
        if let agentAction = parsedOptions.agentAction {
            AgentServiceManager.runAndExit(action: agentAction)
        }
        if parsedOptions.daemonOnly {
            RuntimeFactory.runDaemonAndExit(options: parsedOptions)
        }

        self.options = parsedOptions
        let builtRuntime: JanusHostRuntime?
        let builtError: String?
        do {
            let built = try RuntimeFactory.buildRuntime(options: parsedOptions)
            try built.start()
            builtRuntime = built
            builtError = nil
        } catch {
            builtRuntime = nil
            builtError = String(describing: error)
        }
        self.runtime = builtRuntime
        self.startupError = builtError
        self.lifecycleController = HostLifecycleController(runtime: builtRuntime)
        _updaterController = StateObject(wrappedValue: JanusUpdaterController())
        _uiModel = StateObject(
            wrappedValue: HostUIModel(
                runtime: builtRuntime,
                startupError: builtError,
                options: parsedOptions
            )
        )
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(
                runtime: runtime,
                uiModel: uiModel,
                updaterController: updaterController
            )
        } label: {
            MenuBarLabelView(openSettingsOnLaunch: options.openSettings)
        }
        .menuBarExtraStyle(.menu)

        Window("Janus Host", id: "janus-host-status") {
            SettingsView(
                uiModel: uiModel,
                updaterController: updaterController,
                initialShowAddTarget: options.openAddTarget
            )
        }
        .defaultSize(
            width: JanusHostTokens.windowDefaultWidth,
            height: JanusHostTokens.windowDefaultHeight
        )

        Settings {
            SettingsView(
                uiModel: uiModel,
                updaterController: updaterController,
                initialShowAddTarget: false
            )
        }
    }
}

private struct MenuBarLabelView: View {
    @Environment(\.openWindow) private var openWindow
    let openSettingsOnLaunch: Bool
    @State private var didHandleLaunchOpen = false

    var body: some View {
        Label("Janus", systemImage: "lock.shield.fill")
            .task {
                guard openSettingsOnLaunch, !didHandleLaunchOpen else { return }
                didHandleLaunchOpen = true
                openWindow(id: "janus-host-status")
                NSApp.activate(ignoringOtherApps: true)
            }
    }
}

private struct MenuBarContentView: View {
    @Environment(\.openWindow) private var openWindow
    let runtime: JanusHostRuntime?
    @ObservedObject var uiModel: HostUIModel
    @ObservedObject var updaterController: JanusUpdaterController

    var body: some View {
        Text(uiModel.menuBarStatusText)

        if let feedback = uiModel.policyFeedback, feedback.isError {
            Text("Policy Error: \(feedback.text)")
        }

        Divider()

        Button("Open Status & Settings…") {
            uiModel.refresh()
            openWindow(id: "janus-host-status")
            NSApp.activate(ignoringOtherApps: true)
        }

        Button("Reload Policy") {
            uiModel.reloadPolicy()
        }

        Text("LaunchAgent: \(uiModel.launchAgentDisplayStatus)")

        Divider()

        Button("Check for Updates…") {
            updaterController.checkForUpdates()
        }
        .disabled(!updaterController.canCheckForUpdates)

        Divider()

        Button("Quit Janus") {
            runtime?.stop()
            NSApp.terminate(nil)
        }
        .keyboardShortcut("q")
    }
}
