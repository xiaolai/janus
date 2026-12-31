import Darwin
import Foundation
import JanusCapabilityAppleEvents
import JanusCapabilityAX
import JanusCapabilityCapture
import JanusCapabilityIdentity
import JanusCapabilityInput
import JanusCapabilityTCC
import JanusCapabilityWorkspace
import JanusHostCore
import JanusPolicy
import JanusProtocol
import JanusTransport

enum AgentAction: Sendable {
    case status
    case register
    case unregister
}

enum JanusSidebarSection: String, CaseIterable, Identifiable, Hashable, Sendable {
    case overview
    case allowlist
    case permissions
    case tccCleaner
    case stepUpAuth
    case service

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview:
            return "Overview"
        case .allowlist:
            return "Allowlist"
        case .permissions:
            return "Permissions"
        case .tccCleaner:
            return "TCC Cleaner"
        case .stepUpAuth:
            return "Step-Up Auth"
        case .service:
            return "Service & Updates"
        }
    }

    var systemImage: String {
        switch self {
        case .overview:
            return "shield.lefthalf.filled"
        case .allowlist:
            return "list.bullet.rectangle.portrait"
        case .permissions:
            return "hand.raised"
        case .tccCleaner:
            return "shield.checkered"
        case .stepUpAuth:
            return "person.badge.key"
        case .service:
            return "gearshape.2"
        }
    }

    static func parse(_ raw: String) -> JanusSidebarSection? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "overview":
            return .overview
        case "allowlist":
            return .allowlist
        case "permissions":
            return .permissions
        case "tcc-cleaner", "tcc_cleaner", "tcccleaner", "tcc":
            return .tccCleaner
        case "step-up-auth", "step_up_auth", "stepup", "step-up", "auth":
            return .stepUpAuth
        case "service", "updates", "service-updates":
            return .service
        default:
            return nil
        }
    }
}

struct DaemonOptions: Sendable {
    static let defaultAllowedPeerBundleIDs: Set<String> = [
        "com.lixiaolai.janus.cli",
        "com.lixiaolai.janus.mcp",
    ]

    var daemonOnly: Bool = false
    var openSettings: Bool = false
    var openAddTarget: Bool = false
    var openTOTPEnroll: Bool = false
    var initialSection: JanusSidebarSection = .overview
    var tccFixtureDBPath: String? = nil
    var agentAction: AgentAction? = nil
    var socketPath: String = JanusSocketPath.defaultPath
    var allowlistPath: String = JanusSocketPath.defaultAllowlistPath
    var auditLogPath: String = JanusSocketPath.defaultAuditLogPath
    var allowAdhocDev: Bool = false
    var enableSyntheticInput: Bool = false
    var allowedPeerBundles: Set<String> = DaemonOptions.defaultAllowedPeerBundleIDs

    static func parse(arguments: [String]) -> DaemonOptions {
        var opts = DaemonOptions()
        var customBundles: Set<String> = []
        var sawCustomBundle = false
        var sawExplicitSection = false
        var i = 1
        while i < arguments.count {
            let arg = arguments[i]
            switch arg {
            case "--daemon-only":
                opts.daemonOnly = true
            case "--open-settings":
                opts.openSettings = true
            case "--section":
                if i + 1 < arguments.count {
                    if let parsed = JanusSidebarSection.parse(arguments[i + 1]) {
                        opts.initialSection = parsed
                        sawExplicitSection = true
                    }
                    opts.openSettings = true
                    i += 1
                }
            case "--open-add-target":
                opts.openSettings = true
                opts.openAddTarget = true
                if !sawExplicitSection {
                    opts.initialSection = .allowlist
                }
            case "--open-totp-enroll":
                opts.openSettings = true
                opts.openTOTPEnroll = true
                if !sawExplicitSection {
                    opts.initialSection = .stepUpAuth
                }
            case "--tcc-fixture-db":
                if i + 1 < arguments.count {
                    opts.tccFixtureDBPath = arguments[i + 1]
                    i += 1
                }
            case "--agent-status":
                opts.agentAction = .status
            case "--register-agent":
                opts.agentAction = .register
            case "--unregister-agent":
                opts.agentAction = .unregister
            case "--allow-adhoc-dev":
                opts.allowAdhocDev = true
            case "--enable-synthetic-input":
                opts.enableSyntheticInput = true
            case "--socket":
                if i + 1 < arguments.count {
                    opts.socketPath = arguments[i + 1]
                    i += 1
                }
            case "--allowlist":
                if i + 1 < arguments.count {
                    opts.allowlistPath = arguments[i + 1]
                    i += 1
                }
            case "--audit-log":
                if i + 1 < arguments.count {
                    opts.auditLogPath = arguments[i + 1]
                    i += 1
                }
            case "--allow-peer-bundle":
                if i + 1 < arguments.count {
                    sawCustomBundle = true
                    customBundles.insert(arguments[i + 1])
                    i += 1
                }
            default:
                break
            }
            i += 1
        }
        if sawCustomBundle {
            opts.allowedPeerBundles = customBundles
        }
        return opts
    }
}

enum RuntimeFactory {
    static func buildRuntime(options: DaemonOptions) throws -> JanusHostRuntime {
        let allowlist: AllowlistConfig
        if FileManager.default.fileExists(atPath: options.allowlistPath) {
            allowlist = try AllowlistLoader.load(from: options.allowlistPath)
        } else {
            allowlist = .empty
        }

        let auditLog = try AuditLog(path: options.auditLogPath)
        let authenticator: any PeerAuthenticator
        if options.allowAdhocDev {
            authenticator = DarwinPeerAuthenticator(mode: .allowAdhocDev(allowedUID: getuid()))
        } else {
            authenticator = DarwinPeerAuthenticator(mode: .sameTeam(allowedBundleIDs: options.allowedPeerBundles))
        }

        let tracker = LaunchGenerationTracker()
        let providers: [any CapabilityProvider] = [
            WindowTitleCapabilityProvider(tracker: tracker),
            AXTreeCapabilityProvider(tracker: tracker),
            WindowsListCapabilityProvider(tracker: tracker),
            CaptureCapabilityProvider(tracker: tracker),
            AppleEventsCapabilityProvider(),
            WorkspaceReadCapabilityProvider(),
            WorkspaceWriteCapabilityProvider(),
            WorkspaceListCapabilityProvider(),
            WorkspaceStatCapabilityProvider(),
            InputCapabilityProvider(
                environmentGate: InputEnvironmentGate(flagEnabled: options.enableSyntheticInput)
            ),
            TCCInspectCapabilityProvider(),
            TCCOrphansCapabilityProvider(),
            TCCResetCapabilityProvider(),
        ]
        let registry = CapabilityRegistry(providers: providers)

        return JanusHostRuntime(
            hostVersion: JanusVersion.current,
            socketPath: options.socketPath,
            allowlist: allowlist,
            auditLog: auditLog,
            authenticator: authenticator,
            registry: registry,
            sessionProvider: SystemSessionProbe(),
            totpStore: KeychainTOTPStore()
        )
    }

    static func runDaemonAndExit(options: DaemonOptions) -> Never {
        do {
            let runtime = try buildRuntime(options: options)
            try runtime.start()

            let ready: [String: Any] = [
                "status": "ready",
                "socket": options.socketPath,
                "policyVersion": runtime.allowlist.policyVersion,
                "pid": getpid(),
                "authMode": options.allowAdhocDev ? "allow-adhoc-dev" : "same-team",
            ]
            if let data = try? JSONSerialization.data(withJSONObject: ready, options: [.sortedKeys]),
               let line = String(data: data, encoding: .utf8) {
                print(line)
                fflush(stdout)
            }

            signal(SIGTERM, SIG_IGN)
            signal(SIGINT, SIG_IGN)
            let sigQueue = DispatchQueue(label: "com.lixiaolai.janus.host.signals")
            let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
            let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)

            let shutdown: @Sendable () -> Void = {
                runtime.stop()
                exit(0)
            }
            termSource.setEventHandler(handler: shutdown)
            intSource.setEventHandler(handler: shutdown)
            termSource.resume()
            intSource.resume()

            dispatchMain()
        } catch {
            let errObj: [String: Any] = [
                "status": "error",
                "error": String(describing: error),
            ]
            if let data = try? JSONSerialization.data(withJSONObject: errObj, options: [.sortedKeys]),
               let line = String(data: data, encoding: .utf8) {
                fputs(line + "\n", stderr)
                fflush(stderr)
            }
            exit(1)
        }
    }
}
