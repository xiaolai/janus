import Combine
import Foundation
import Sparkle

@MainActor
final class JanusUpdaterController: ObservableObject {
    @Published private(set) var canCheckForUpdates: Bool = false

    let feedURLString: String?
    let isUpdaterActive: Bool

    private let controller: SPUStandardUpdaterController
    private var canCheckCancellable: AnyCancellable?

    init() {
        let feedURL = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String
        let shouldStart = Bundle.main.bundleURL.pathExtension == "app" && feedURL != nil

        self.feedURLString = feedURL
        self.isUpdaterActive = shouldStart
        self.controller = SPUStandardUpdaterController(
            startingUpdater: shouldStart,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        self.canCheckForUpdates = controller.updater.canCheckForUpdates
        self.canCheckCancellable = controller.updater
            .publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] canCheck in
                self?.canCheckForUpdates = canCheck
            }
    }

    var automaticallyChecksForUpdates: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set {
            objectWillChange.send()
            controller.updater.automaticallyChecksForUpdates = newValue
        }
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }
}
