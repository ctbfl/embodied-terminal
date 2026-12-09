import AppKit
import Combine
import Darwin

/// Connects clipboard and terminal link actions to media preview.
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

    func previewHyperlink(_ file: URL, from surface: Ghostty.SurfaceView, anchoredAt anchor: NSPoint) {
        let rules = settings.fileRules
        guard let renderer = rules.renderer(forPath: file.path), renderer != .hidden else { return }
        if surface.sshSession.hasForegroundSession {
            guard let target = surface.sshSession.uploadTarget else { return }
            MediaFilePreview.shared.show(path: file.path, source: target.source, renderer: renderer,
                                         relativeTo: surface.window, anchoredAt: anchor)
            return
        }

        let preview = MediaFilePreview.shared
        switch UntrustedURL(file.absoluteString).decision {
        case .allow(let localFile):
            if !preview.showLocal(localFile, relativeTo: surface.window, anchoredAt: anchor, rules: rules) {
                preview.showLocalError(file, message: "The target format cannot be previewed.",
                                       relativeTo: surface.window, anchoredAt: anchor)
            }
        case .deny(let reason):
            preview.showLocalError(file, message: reason.message, relativeTo: surface.window, anchoredAt: anchor)
        case .confirm:
            assertionFailure("Expected a file URL for media preview")
        }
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
            preview.showLocal(file, relativeTo: window, failureMode: .silent, rules: rules)
            return
        }

        let surface = (window?.windowController as? BaseTerminalController)?.focusedSurface
        guard let selection = MediaFilePreview.clipboardFilePath(from: text, rules: rules) else { return }
        if let pane = surface?.sshSession, pane.hasForegroundSession {
            guard let surface, let window, NSApp.isActive, NSApp.keyWindow === window,
                  let target = pane.uploadTarget else { return }
            let revision = NSPasteboard.general.changeCount
            preview.showClipboardFile(selection, source: target.source, lastShellDirectory: target.lastShellDirectory,
                                      relativeTo: window) { [weak surface, weak window] in
                guard let surface, let window, NSApp.isActive, NSApp.keyWindow === window,
                      let controller = window.windowController as? BaseTerminalController,
                      controller.focusedSurface === surface, NSPasteboard.general.changeCount == revision else { return false }
                return surface.sshSession.uploadTarget?.sessionID == target.sessionID
            }
            return
        }

        let cwd: String? = if let surface, NSApp.isActive, NSApp.keyWindow === window,
                              !selection.path.hasPrefix("/"), !selection.path.hasPrefix("~/") {
            surface.pwd ?? Self.localShellDirectory(foregroundPID: surface.surfaceModel?.foregroundPID)
        } else {
            nil
        }
        if let file = MediaFilePreview.localURL(from: text, workingDirectory: cwd, rules: rules) {
            preview.showLocal(file, relativeTo: window, failureMode: .silent, rules: rules)
        }
    }

    nonisolated static func localShellDirectory(foregroundPID: Int?) -> String? {
        guard let foregroundPID, let pid = pid_t(exactly: foregroundPID), pid > 1 else { return nil }

        // Only fall back to the process directory at a shell prompt. An SSH
        // client or a foreground app can have an unrelated local directory.
        var nameBuffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        let name: String? = nameBuffer.withUnsafeMutableBufferPointer { buffer in
            guard let start = buffer.baseAddress, proc_name(pid, start, UInt32(buffer.count)) > 0 else { return nil }
            return String(validatingCString: start)
        }
        guard let name, Self.localShellNames.contains(name) else { return nil }

        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { buffer in
            guard let path = String(bytes: buffer.prefix(while: { $0 != 0 }), encoding: .utf8),
                  path.hasPrefix("/") else { return nil }
            return path
        }
    }

    private nonisolated static let localShellNames: Set<String> = [
        "ash", "bash", "csh", "dash", "elvish", "fish", "ksh", "nu", "pwsh", "sh", "tcsh", "zsh",
    ]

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
