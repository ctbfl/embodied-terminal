import AppKit
import Combine

/// Connects the clipboard preference and the currently active terminal to media preview.
@MainActor
final class MediaPreviewCoordinator {
    let settings = RemotePreviewSettings()
    private let mediaClipboard = MediaClipboardObserver()
    private var subscription: AnyCancellable?
    private weak var lastTerminalWindow: NSWindow?

    func start() {
        mediaClipboard.onChange = { [weak self] in self?.previewClipboardMedia(text: $0, files: $1) }
        subscription = settings.$automaticPreview
            .sink { [weak self] enabled in self?.updateAutomaticMediaPreview(enabled) }
    }

    func stop() {
        subscription?.cancel()
        mediaClipboard.stop()
    }

    func windowDidBecomeKey(_ window: NSWindow?) {
        if window?.windowController is BaseTerminalController { lastTerminalWindow = window }
    }

    private func previewClipboardMedia(text: String?, files: [URL]) {
        let preview = MediaFilePreview.shared
        preview.cancelPendingPreview()
        let window = terminalWindow
        if !files.isEmpty {
            if files.count == 1 { preview.showLocal(files[0], relativeTo: window) }
            return
        }
        guard let text else { return }
        if let latex = MathPreview.clipboardBody(from: text) {
            preview.showFormula(latex, relativeTo: window)
            return
        }
        if let file = MediaFilePreview.explicitLocalURL(from: text) {
            preview.showLocal(file, relativeTo: window)
            return
        }

        let surface = (window?.windowController as? BaseTerminalController)?.focusedSurface
        let remotePath = MediaFilePreview.mediaPath(from: text)
        if let pane = surface?.sshSession, pane.hasForegroundSession {
            guard let remotePath else { return }
            if let target = pane.uploadTarget {
                preview.show(path: remotePath, source: target.source, relativeTo: window)
            } else {
                preview.showUnconfirmed(path: remotePath, relativeTo: window)
            }
            return
        }

        let defaultHost = settings.defaultHost
        if let file = MediaFilePreview.localURL(from: text, workingDirectory: surface?.pwd),
           preview.showLocal(file, relativeTo: window, allowMissing: defaultHost != nil && remotePath != nil) {
            return
        }
        if let defaultHost, let remotePath {
            preview.show(path: remotePath, source: .defaultHost(defaultHost), relativeTo: window)
        }
    }

    private var terminalWindow: NSWindow? {
        let orderedWindows = NSApp.orderedWindows
        let lastWindow = lastTerminalWindow.flatMap { window in
            orderedWindows.contains(window) ? window : nil
        }
        let candidates = [NSApp.keyWindow, lastWindow, NSApp.mainWindow].compactMap { $0 } + orderedWindows
        return candidates.first { $0.windowController is BaseTerminalController }
    }

    private func updateAutomaticMediaPreview(_ enabled: Bool) {
        if enabled {
            mediaClipboard.start()
        } else {
            mediaClipboard.stop()
            MediaFilePreview.shared.dismiss()
        }
    }
}
