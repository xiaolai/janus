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
                NSApplication.shared.terminate(nil)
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
    @State private var updaterController: JanusUpdaterController
    @State private var uiModel: HostUIModel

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
        _updaterController = State(initialValue: JanusUpdaterController())
        _uiModel = State(
            initialValue: HostUIModel(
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
            MenuBarLabelView(
                uiModel: uiModel,
                openSettingsOnLaunch: options.openSettings
            )
        }
        .menuBarExtraStyle(.menu)

        Window("Janus Host", id: "janus-host-status") {
            HostWorkspaceView(
                uiModel: uiModel,
                updaterController: updaterController,
                initialSection: options.initialSection,
                initialShowAddTarget: options.openAddTarget,
                initialShowTOTPEnroll: options.openTOTPEnroll
            )
        }
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
        .defaultSize(
            width: JanusHostTokens.windowDefaultWidth,
            height: JanusHostTokens.windowDefaultHeight
        )

        Settings {
            SettingsView(
                uiModel: uiModel,
                updaterController: updaterController
            )
        }
    }
}

private struct MenuBarLabelView: View {
    @Environment(\.openWindow) private var openWindow
    let uiModel: HostUIModel
    let openSettingsOnLaunch: Bool
    @State private var didHandleLaunchOpen = false

    var body: some View {
        let leaseCount = uiModel.activeElevationLeaseCount
        Group {
            if leaseCount > 0 {
                Label {
                    Text("Janus (\(leaseCount))")
                        .monospacedDigit()
                } icon: {
                    Image(systemName: "lock.open.fill")
                        .foregroundStyle(.orange)
                }
            } else {
                Label("Janus", systemImage: "lock.shield.fill")
            }
        }
        .task {
            guard openSettingsOnLaunch, !didHandleLaunchOpen else { return }
            didHandleLaunchOpen = true
            openWindow(id: "janus-host-status")
            NSApplication.shared.activate()
        }
    }
}

private struct MenuBarContentView: View {
    @Environment(\.openWindow) private var openWindow
    let runtime: JanusHostRuntime?
    let uiModel: HostUIModel
    let updaterController: JanusUpdaterController

    var body: some View {
        Section {
            Text(uiModel.menuBarStatusText)

            if uiModel.activeElevationLeaseCount > 0 {
                Button("Revoke Elevation (\(uiModel.activeElevationLeaseCount))") {
                    uiModel.revokeAllLeases()
                }
            }

            if let feedback = uiModel.policyFeedback, feedback.isError {
                Text("Policy Error: \(feedback.text)")
            }
        }
        .task {
            uiModel.refresh()
        }

        Section {
            Button("Open Status & Settings…") {
                uiModel.refresh()
                openWindow(id: "janus-host-status")
                NSApplication.shared.activate()
            }
            .keyboardShortcut(",", modifiers: .command)

            Button("Refresh Status") {
                uiModel.refresh()
            }
            .keyboardShortcut("r", modifiers: .command)

            Button("Reload Policy") {
                uiModel.reloadPolicy()
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])

            Text("LaunchAgent: \(uiModel.launchAgentDisplayStatus)")
        }

        Section {
            Button("Check for Updates…") {
                updaterController.checkForUpdates()
            }
            .disabled(!updaterController.canCheckForUpdates)
        }

        Section {
            Button("Quit Janus") {
                runtime?.stop()
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
        }
    }
}
