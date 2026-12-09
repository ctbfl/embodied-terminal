import Sparkle
import Testing
@testable import Ghostty

struct UpdateControllerTests {
    @MainActor @Test func installationAllowsTheRestartUntilTheUpdateCycleEnds() {
        let controller = UpdateController()
        let updater = controller.updater
        #expect(!controller.shouldTerminateWithoutWarning)
        controller.updater(updater, willInstallUpdate: .empty())
        #expect(controller.shouldTerminateWithoutWarning)
        controller.updater(updater, didFinishUpdateCycleFor: .updates, error: nil)
        #expect(!controller.shouldTerminateWithoutWarning)
    }
}
