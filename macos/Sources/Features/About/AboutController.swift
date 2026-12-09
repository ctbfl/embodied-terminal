import Foundation
import Cocoa
import SwiftUI

class AboutController: NSWindowController {
    static let shared: AboutController = AboutController()

    override var windowNibName: NSNib.Name? { "About" }

    override func windowDidLoad() {
        guard let window = window else { return }
        window.isMovableByWindowBackground = true
        let content = NSHostingView(rootView: AboutView())
        window.contentView = content
        window.setContentSize(content.fittingSize)
        window.backgroundColor = .textBackgroundColor
        window.titlebarAppearsTransparent = true
        window.center()
    }

    // MARK: - Functions

    func show() {
        window?.makeKeyAndOrderFront(nil)
    }

    func hide() {
        window?.close()
    }

    // MARK: - First Responder

    @IBAction func close(_ sender: Any) {
        self.window?.performClose(sender)
    }

    @IBAction func closeWindow(_ sender: Any) {
        self.window?.performClose(sender)
    }

    // This is called when "escape" is pressed.
    @objc func cancel(_ sender: Any?) {
        close()
    }
}
