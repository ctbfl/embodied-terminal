import AppKit
import Combine

/// Connects the clipboard preference and the currently active terminal to media preview.
@MainActor
final class MediaPreviewCoordinator {
    let settings = RemotePreviewSettings()
    private let mediaClipboard = MediaClipboardObserver()
    private var subscription: AnyCancellable?
    private var fileRulesSubscription: AnyCancellable?
    private weak var lastTerminalWindow: NSWindow?

    func start() {
        mediaClipboard.onChange = { [weak self] in self?.previewClipboardMedia(text: $0, files: $1) }
        subscription = settings.$automaticPreview
            .sink { [weak self] enabled in self?.updateAutomaticMediaPreview(enabled) }
        fileRulesSubscription = settings.$fileRules.dropFirst().sink { _ in MediaFilePreview.shared.dismiss() }
    }

    func stop() {
        subscription?.cancel()
        fileRulesSubscription?.cancel()
        mediaClipboard.stop()
    }

    func windowDidBecomeKey(_ window: NSWindow?) {
        if window?.windowController is BaseTerminalController { lastTerminalWindow = window }
    }

    private func previewClipboardMedia(text: String?, files: [URL]) {
        let preview = MediaFilePreview.shared
        preview.cancelPendingPreview()
        let window = terminalWindow
        let rules = settings.fileRules
        if !files.isEmpty {
            if files.count == 1 { preview.showLocal(files[0], relativeTo: window, rules: rules) }
            return
        }
        guard let text else { return }
        if let latex = MathPreview.clipboardBody(from: text) {
            preview.showFormula(latex, relativeTo: window)
            return
        }
        if let file = MediaFilePreview.explicitLocalURL(from: text, rules: rules) {
            preview.showLocal(file, relativeTo: window, rules: rules)
            return
        }

        let surface = (window?.windowController as? BaseTerminalController)?.focusedSurface
        let selection = MediaFilePreview.clipboardFilePath(from: text, rules: rules)
        let revision = NSPasteboard.general.changeCount
        if let pane = surface?.sshSession, pane.hasForegroundSession {
            guard let surface, let window, NSApp.isActive, NSApp.keyWindow === window,
                  let target = pane.uploadTarget, let selection else { return }
            preview.showClipboardFile(selection, source: target.source, lastShellDirectory: target.lastShellDirectory,
                                      relativeTo: window) { [weak surface, weak window] in
                guard let surface, let window, NSApp.isActive, NSApp.keyWindow === window,
                      let controller = window.windowController as? BaseTerminalController,
                      controller.focusedSurface === surface, NSPasteboard.general.changeCount == revision else { return false }
                return surface.sshSession.uploadTarget?.sessionID == target.sessionID
            }
            return
        }

        let defaultHost = settings.defaultHost
        if let file = MediaFilePreview.localURL(from: text, workingDirectory: surface?.pwd, rules: rules),
           preview.showLocal(file, relativeTo: window, allowMissing: defaultHost != nil && selection?.isAbsolute == true, rules: rules) {
            return
        }
        if let defaultHost, let selection, selection.isAbsolute {
            preview.showClipboardFile(selection, source: .defaultHost(defaultHost), relativeTo: window) { [weak self, weak window] in
                guard let self, self.settings.defaultHost == defaultHost,
                      NSPasteboard.general.changeCount == revision else { return false }
                return self.terminalWindow === window
            }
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
