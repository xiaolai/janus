import Combine
import Foundation
import JanusCapabilityAX
import JanusCapabilityCapture
import JanusHostCore
import JanusProtocol
import SwiftUI

struct SettingsView: View {
    let runtime: JanusHostRuntime?
    let startupError: String?
    @ObservedObject var updaterController: JanusUpdaterController

    @State private var health: HealthReport?
    @State private var axGranted: Bool = AXHelpers.isAccessibilityTrusted()
    @State private var sckGranted: Bool = CaptureCapabilityProvider.isScreenCaptureGranted()

    private let refreshTimer = Timer.publish(every: 2.0, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section("Host Status") {
                if let startupError {
                    LabeledContent("State", value: "Startup Error")
                    Text(startupError)
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if let health {
                    LabeledContent("Status", value: health.status)
                    LabeledContent("Host Version", value: health.hostVersion)
                    LabeledContent("Policy Version", value: health.policyVersion)
                    LabeledContent("Uptime (ms)", value: "\(health.uptimeMs)")
                    LabeledContent("Open Breakers", value: health.openBreakers.isEmpty ? "None" : health.openBreakers.joined(separator: ", "))
                    if let readiness = health.readiness {
                        LabeledContent("Session State", value: readiness.sessionState)
                    }
                } else {
                    LabeledContent("Status", value: "Initializing")
                }
                Button("Refresh Status") {
                    refresh()
                }
            }

            Section("Updates") {
                LabeledContent("Version", value: JanusVersion.current)
                Toggle(
                    "Automatically check for updates",
                    isOn: Binding(
                        get: { updaterController.automaticallyChecksForUpdates },
                        set: { updaterController.automaticallyChecksForUpdates = $0 }
                    )
                )
                .disabled(!updaterController.isUpdaterActive)
                Button("Check for Updates…") {
                    updaterController.checkForUpdates()
                }
                .disabled(!updaterController.canCheckForUpdates)
            }

            Section("System Permissions") {
                HStack {
                    LabeledContent("Accessibility", value: axGranted ? "Granted" : "Required")
                    Spacer()
                    Button("Request Accessibility Access") {
                        _ = AXHelpers.requestAccessibilityPrompt()
                        refresh()
                    }
                }

                HStack {
                    LabeledContent("Screen Recording", value: sckGranted ? "Granted" : "Required")
                    Spacer()
                    Button("Request Screen Recording Access") {
                        _ = CaptureCapabilityProvider.requestScreenCapturePrompt()
                        refresh()
                    }
                }
            }

            Section("Allowlisted Targets") {
                if let targets = runtime?.allowlist.targets, !targets.isEmpty {
                    ForEach(targets, id: \.id) { target in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(target.id).font(.headline)
                            Text(target.bundleIdentifier)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("Ops: \(target.allowedOperations.joined(separator: ", "))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text("No allowlisted targets configured (fail-closed).")
                        .foregroundStyle(.secondary)
                }
            }

            if let capabilities = health?.readiness?.capabilities, !capabilities.isEmpty {
                Section("Capabilities") {
                    ForEach(capabilities, id: \.name) { cap in
                        LabeledContent(cap.name, value: cap.status)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .frame(minWidth: 480, minHeight: 420)
        .onAppear {
            refresh()
        }
        .onReceive(refreshTimer) { _ in
            refresh()
        }
    }

    private func refresh() {
        health = runtime?.buildHealthReport()
        axGranted = AXHelpers.isAccessibilityTrusted()
        sckGranted = CaptureCapabilityProvider.isScreenCaptureGranted()
    }
}
