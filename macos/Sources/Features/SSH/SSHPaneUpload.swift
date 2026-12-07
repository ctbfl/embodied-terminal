import AppKit
import Combine

/// Owns file-drop and upload menu interactions for one terminal pane.
@MainActor
final class SSHPaneUpload: NSObject, ObservableObject {
    enum DropTarget {
        case session(PaneSSHSession.UploadTarget)
        case unconfirmed
    }

    @Published private(set) var dropDestination: String?
    private weak var surface: Ghostty.SurfaceView?
    private let session: PaneSSHSession
    private var dropTarget: DropTarget?

    init(surface: Ghostty.SurfaceView, session: PaneSSHSession) {
        self.surface = surface
        self.session = session
    }

    var activeTarget: DropTarget? {
        // Finder can be the key app while dragging. Use the split selected in
        // this window, even when the terminal does not have keyboard focus.
        guard let surface, let window = surface.window, window.attachedSheet == nil,
              let controller = window.windowController as? BaseTerminalController else { return nil }
        guard controller.focusedSurface === surface ||
                (controller.focusedSurface == nil && surface.isFirstResponder) else { return nil }
        if let target = session.uploadTarget { return .session(target) }
        return session.hasForegroundSession ? .unconfirmed : nil
    }

    var targetForDrop: DropTarget? {
        NSEvent.modifierFlags.contains(.option) ? nil : dropTarget
    }

    func beginDrag(hasFiles: Bool) {
        dropTarget = hasFiles ? activeTarget : nil
        updateDrag()
    }

    func updateDrag() {
        let destination: String?
        switch targetForDrop {
        case let .session(target): destination = target.source.displayName
        case .unconfirmed, nil: destination = nil
        }
        if dropDestination != destination { dropDestination = destination }
    }

    func endDrag() {
        dropTarget = nil
        updateDrag()
    }

    /// A nil result passes the drop back to the surface's usual paste handler.
    func performDrop(from pasteboard: NSPasteboard) -> Bool? {
        guard let target = targetForDrop else { return nil }
        guard let files = pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
            !files.isEmpty else { return false }
        return presentFiles(files, target: target)
    }

    @discardableResult
    func presentFiles(_ files: [URL], target: DropTarget) -> Bool {
        guard let window = surface?.window, window.attachedSheet == nil else { return false }
        if case let .session(target) = target, session.uploadTarget?.sessionID == target.sessionID {
            SSHUploadSheet.show(files: files, target: target, session: session, window: window)
        } else {
            showUnconfirmedDestination(in: window)
        }
        return true
    }

    func addMenuItems(to menu: NSMenu) {
        guard session.hasForegroundSession else { return }
        let item = menu.addItem(
            withTitle: "Upload Files to SSH…", action: #selector(selectFiles(_:)), keyEquivalent: "")
        item.target = self
        item.setImageIfDesired(systemSymbolName: "arrow.up.doc")

        guard session.uploadTarget != nil else { return }
        let setup = NSMenuItem(title: "Copy SSH Directory Tracking Command", action: nil, keyEquivalent: "")
        let shells = NSMenu()
        for shell in SSHShellDirectoryHook.allCases {
            let entry = shells.addItem(
                withTitle: shell.rawValue, action: #selector(copyDirectoryTrackingCommand(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = shell.rawValue
        }
        setup.submenu = shells
        menu.addItem(setup)
    }

    @objc private func selectFiles(_ sender: Any?) {
        guard let window = surface?.window, window.attachedSheet == nil else { return }
        guard let target = session.uploadTarget else {
            showUnconfirmedDestination(in: window)
            return
        }
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        picker.prompt = "Select Files"
        picker.beginSheetModal(for: window) { [weak self, weak window] response in
            guard let self, let window, response == .OK else { return }
            SSHUploadSheet.show(files: picker.urls, target: target, session: self.session, window: window)
        }
    }

    private func showUnconfirmedDestination(in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "SSH destination could not be confirmed"
        alert.informativeText = "Open a new pane with the final host’s SSH alias or a supported jump configuration."
        alert.beginSheetModal(for: window)
    }

    @objc private func copyDirectoryTrackingCommand(_ sender: NSMenuItem) {
        guard let target = session.uploadTarget, let window = surface?.window,
              let name = sender.representedObject as? String,
              let shell = SSHShellDirectoryHook(rawValue: name) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(shell.command(sessionID: target.sessionID), forType: .string)

        let alert = NSAlert()
        alert.messageText = "SSH directory tracking command copied"
        alert.informativeText = "Paste and run the command at the \(shell.rawValue) prompt on "
            + "\(target.destination). It reports directory changes for this SSH session."
        alert.beginSheetModal(for: window)
    }
}
