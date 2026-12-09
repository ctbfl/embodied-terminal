#if DEBUG
import AppKit

/// Local previews of the update results, without an update feed or install.
enum UpdateSimulator: String {
    case available = "1"
    case upToDate = "latest"

    func show() {
        let alert = NSAlert()
        switch self {
        case .available:
            alert.messageText = "A new version is available"
            alert.informativeText = "Embodied Terminal 0.2.1 is ready to download and install."
            alert.addButton(withTitle: "Install Update")
            alert.addButton(withTitle: "Later")
        case .upToDate:
            alert.messageText = "You're up to date"
            alert.informativeText = "You’re running the latest version of Embodied Terminal."
            alert.addButton(withTitle: "OK")
        }
        alert.window.title = "Update Preview"
        alert.runModal()
    }
}
#endif
