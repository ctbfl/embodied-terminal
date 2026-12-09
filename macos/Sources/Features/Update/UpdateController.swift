import Foundation
import Sparkle

/// Configures Sparkle's standalone update windows for signed releases.
final class UpdateController: NSObject, SPUUpdaterDelegate {
    let hasUpdateFeed: Bool
    private(set) var shouldTerminateWithoutWarning = false

    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false,
        updaterDelegate: self,
        userDriverDelegate: nil
    )

    var updater: SPUUpdater { controller.updater }

    override init() {
        let bundle = Bundle.main
        let feed = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String).flatMap(URL.init(string:))
        let publicKey = (bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)
            .flatMap { Data(base64Encoded: $0) }
        hasUpdateFeed = feed?.scheme == "https" && feed?.host != nil && publicKey?.count == 32
        super.init()
    }

    func startUpdater() {
        guard hasUpdateFeed else { return }
        controller.startUpdater()
    }

    func checkForUpdates() {
        guard hasUpdateFeed else { return }
        controller.checkForUpdates(nil)
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        shouldTerminateWithoutWarning = true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        shouldTerminateWithoutWarning = false
    }
}
