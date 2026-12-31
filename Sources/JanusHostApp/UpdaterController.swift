import Foundation
import Observation
import Sparkle

@MainActor
@Observable
final class JanusUpdaterController {
    private(set) var canCheckForUpdates: Bool = false
    private(set) var automaticallyChecksForUpdates: Bool = false

    let feedURLString: String?
    let isLaunchdManaged: Bool
    let isUpdaterActive: Bool

    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?
    @ObservationIgnored private var autoChecksObservation: NSKeyValueObservation?

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) {
        let feedURL = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
        let launchdManaged = Self.isLaunchedByLaunchd(environment: environment, arguments: arguments)
        let isAppBundle = Bundle.main.bundleURL.pathExtension == "app" && feedURL != nil
        let shouldStart = isAppBundle && !launchdManaged

        self.feedURLString = feedURL
        self.isLaunchdManaged = launchdManaged
        self.isUpdaterActive = shouldStart
        self.controller = SPUStandardUpdaterController(
            startingUpdater: shouldStart,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        self.canCheckForUpdates = controller.updater.canCheckForUpdates
        self.automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates

        self.canCheckObservation = controller.updater.observe(
            \.canCheckForUpdates,
            options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let updated = self.controller.updater.canCheckForUpdates
                if self.canCheckForUpdates != updated {
                    self.canCheckForUpdates = updated
                }
            }
        }

        self.autoChecksObservation = controller.updater.observe(
            \.automaticallyChecksForUpdates,
            options: [.new]
        ) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let updated = self.controller.updater.automaticallyChecksForUpdates
                if self.automaticallyChecksForUpdates != updated {
                    self.automaticallyChecksForUpdates = updated
                }
            }
        }
    }

    static func isLaunchedByLaunchd(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        if arguments.contains("--daemon-only") {
            return true
        }
        if let serviceName = environment["XPC_SERVICE_NAME"], !serviceName.isEmpty {
            if serviceName == "com.lixiaolai.janus.host" {
                return true
            }
            if serviceName.hasPrefix("com.lixiaolai.janus.host.") && !serviceName.hasPrefix("application.") {
                return true
            }
        }
        return false
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        controller.updater.automaticallyChecksForUpdates = enabled
        if automaticallyChecksForUpdates != enabled {
            automaticallyChecksForUpdates = enabled
        }
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}
