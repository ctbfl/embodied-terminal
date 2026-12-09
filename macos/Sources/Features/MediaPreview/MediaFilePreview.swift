import AppKit
import OSLog
import Quartz

/// Presents local media and downloaded SSH media in the same preview.
@MainActor
final class MediaFilePreview: NSObject, NSWindowDelegate {
    static let shared = MediaFilePreview()
    nonisolated static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.embodied.terminal", category: "media-preview")

    private nonisolated static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff", "bmp",
    ]
    private nonisolated static let markdownExtensions: Set<String> = ["md", "markdown"]
    private nonisolated static let mediaExtensions = imageExtensions.union([
        "pdf", "mp4", "mov", "m4v", "mp3", "wav", "m4a", "aiff",
    ]).union(markdownExtensions)
    private nonisolated static let maxMarkdownBytes = 4 * 1024 * 1024
    private let maxBytes = 100 * 1024 * 1024
    private var panel: MediaPreviewPanel?
    private var video: RemotePreviewVideoPlayback?
    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    private var directory: URL?
    private var transfer: SSHFileTransfer?
    private var monitor: Task<Void, Never>?
    private var documentTask: Task<Void, Never>?

    nonisolated private static func pathText(from selection: String) -> String {
        var path = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.hasPrefix("```"), path.hasSuffix("```"),
           let firstLine = path.firstIndex(of: "\n"), firstLine < path.index(path.endIndex, offsetBy: -3) {
            path = String(path[path.index(after: firstLine)..<path.index(path.endIndex, offsetBy: -3)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let quote = path.first, ["`", "\"", "'"].contains(quote), path.count > 1, path.last == quote {
            path = String(path.dropFirst().dropLast())
        }
        return path
    }

    nonisolated private static func isMediaPath(_ path: String) -> Bool {
        path.utf8.count <= 4096 && path.rangeOfCharacter(from: .controlCharacters) == nil &&
            mediaExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    nonisolated static func mediaPath(from selection: String) -> String? {
        let path = pathText(from: selection)
        guard path.hasPrefix("/"), isMediaPath(path),
              path.rangeOfCharacter(from: CharacterSet(charactersIn: "*?[]\\")) == nil else { return nil }
        return path
    }

    nonisolated static func supportsLocalMedia(_ file: URL) -> Bool {
        guard file.isFileURL, file.user == nil, file.password == nil,
              file.port == nil, file.query == nil, file.fragment == nil else { return false }
        if let host = file.host, !host.isEmpty, host.lowercased() != "localhost" { return false }
        return file.path.hasPrefix("/") && isMediaPath(file.path)
    }

    nonisolated static func explicitLocalURL(from selection: String) -> URL? {
        let path = pathText(from: selection)
        guard let file = URL(string: path), supportsLocalMedia(file) else { return nil }
        return file
    }

    nonisolated static func localURL(from selection: String, workingDirectory: String?) -> URL? {
        let path = pathText(from: selection)
        if let file = explicitLocalURL(from: path) { return file }
        guard isMediaPath(path) else { return nil }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        if path.hasPrefix("~/") { return URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
        if path.hasPrefix("./") || path.hasPrefix("../"),
           let workingDirectory, workingDirectory.hasPrefix("/") {
            return URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: workingDirectory, isDirectory: true))
                .absoluteURL
        }
        return nil
    }

    /// Returns false for a missing local file when a configured SSH fallback is available.
    @discardableResult
    func showLocal(_ file: URL, relativeTo window: NSWindow?, allowMissing: Bool = false) -> Bool {
        guard Self.supportsLocalMedia(file) else { return false }
        do {
            let values = try file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else {
                beginLocalPreview(file, relativeTo: window)
                fail("Choose a regular media file to preview.")
                return true
            }
            let handle = try FileHandle(forReadingFrom: file)
            try handle.close()
        } catch {
            if allowMissing, Self.isMissingFile(error) { return false }
            beginLocalPreview(file, relativeTo: window)
            fail("Could not open the local file. \(error.localizedDescription)")
            return true
        }

        beginLocalPreview(file, relativeTo: window)
        present(file)
        return true
    }

    func showFormula(_ latex: String, relativeTo window: NSWindow?) {
        let panel = makePanel()
        resetTransfer()
        panel.begin(filename: "LaTeX Formula", destination: "Clipboard", fallbackScreen: window?.screen)
        do {
            let imageView = NSImageView(image: try MathPreview.image(for: latex, fontSize: 28))
            imageView.imageScaling = .scaleProportionallyDown
            let container = NSBox()
            container.boxType = .custom
            container.borderWidth = 0
            container.isTransparent = false
            container.fillColor = .textBackgroundColor
            container.contentViewMargins = NSSize(width: 12, height: 12)
            container.contentView = imageView
            panel.showMedia(container)
        } catch {
            fail("Could not render the formula. \(error.localizedDescription)")
        }
    }

    private func beginLocalPreview(_ file: URL, relativeTo window: NSWindow?) {
        let panel = makePanel()
        resetTransfer()
        panel.begin(filename: file.lastPathComponent, destination: "On This Mac", fallbackScreen: window?.screen)
    }

    nonisolated static func isMissingFile(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return error.code == Int(ENOENT) }
        return error.domain == NSCocoaErrorDomain &&
            [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(error.code)
    }

    func show(path: String, source: SSHFileTransfer.Source, relativeTo window: NSWindow?) {
        let panel = makePanel()
        resetTransfer()
        let filename = (path as NSString).lastPathComponent
        let destination = source.displayName
        let isVideo = Self.videoExtensions.contains((path as NSString).pathExtension.lowercased())
        panel.showMessage(isVideo ? "Opening video from \(destination)…" : "Downloading from \(destination)…")
        panel.begin(filename: filename, destination: destination, fallbackScreen: window?.screen)
        if isVideo {
            openRemoteVideo(path, source: source, filename: filename, in: panel)
            return
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("embodied-preview-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            fail("Could not prepare the preview: \(error.localizedDescription)")
            return
        }
        self.directory = directory

        let file = directory.appendingPathComponent(filename)
        let transfer = SSHFileTransfer(source: source)
        let maxBytes = Self.markdownExtensions.contains(file.pathExtension.lowercased()) ? Self.maxMarkdownBytes : self.maxBytes
        self.transfer = transfer
        monitor = Task {
            do {
                try await transfer.perform { client in
                    try client.download(path, to: file, maxBytes: maxBytes, checkCancellation: transfer.checkCancellation)
                }
                try Task.checkCancellation()
                transfer.cancel()
                self.transfer = nil
                self.monitor = nil
                present(file)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                Self.logger.error("Remote preview transfer failed: \(error.localizedDescription, privacy: .private)")
                fail("Could not download from \(destination). \(error.localizedDescription)")
            }
        }
    }

    private func openRemoteVideo(_ path: String, source: SSHFileTransfer.Source, filename: String, in panel: MediaPreviewPanel) {
        let transfer = SSHFileTransfer(source: source)
        self.transfer = transfer
        monitor = Task { [weak self, weak panel] in
            do {
                let file = try await transfer.perform { try $0.openReadableFile(path) }
                guard let self, let panel, !Task.isCancelled else {
                    transfer.cancel()
                    return
                }
                self.transfer = nil
                self.monitor = nil
                let stream = RemoteVideoStream(transfer: transfer, file: file, path: path)
                let playback = self.makeVideoPlayback()
                let copy = MediaPreviewPanel.RemoteCopy(filename: filename) { destination in
                    try await Self.saveRemoteVideo(path, source: source, to: destination)
                }
                panel.showMedia(playback.view, remoteCopy: copy)
                playback.play(stream: stream)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.fail("Could not open the remote video. \(error.localizedDescription)")
            }
        }
    }

    private nonisolated static func saveRemoteVideo(_ path: String, source: SSHFileTransfer.Source, to destination: URL)
        async throws {
        let transfer = SSHFileTransfer(source: source)
        defer { transfer.cancel() }
        try await transfer.perform { client in
            let file = try client.openReadableFile(path)
            defer { try? client.close(file) }
            try MediaPreviewPanel.saveCopy(to: destination) { copy in
                try client.copy(file, to: copy, checkCancellation: transfer.checkCancellation)
            }
        }
    }

    func showUnconfirmed(path: String, relativeTo window: NSWindow?) {
        let panel = makePanel()
        resetTransfer()
        panel.showMessage("The final SSH destination could not be confirmed for this pane.")
        panel.begin(filename: (path as NSString).lastPathComponent, destination: "SSH", fallbackScreen: window?.screen)
    }

    func windowWillClose(_ notification: Notification) {
        resetTransfer()
        panel = nil
    }

    func cancelPendingPreview() {
        guard monitor != nil || documentTask != nil else { return }
        dismiss()
    }

    func dismiss() {
        panel?.close()
    }

    private func present(_ file: URL) {
        guard let panel else { return }
        let fileExtension = file.pathExtension.lowercased()
        if Self.markdownExtensions.contains(fileExtension) {
            presentMarkdown(file, in: panel)
            return
        }
        if Self.videoExtensions.contains(fileExtension) {
            let video = makeVideoPlayback()
            panel.showMedia(video.view, file: file)
            video.play(file: file)
            Self.logger.notice("Starting native video preview")
            return
        }

        guard let preview = QLPreviewView(frame: .zero, style: .normal) else {
            fail("Quick Look could not open the file.")
            return
        }
        panel.showMedia(preview, file: file, supportsImageZoom: Self.imageExtensions.contains(file.pathExtension.lowercased()))
        preview.previewItem = file as NSURL
        Self.logger.notice("Remote media is ready in Quick Look")
    }

    private func makeVideoPlayback() -> RemotePreviewVideoPlayback {
        let playback = RemotePreviewVideoPlayback()
        playback.onError = { [weak self] error in self?.fail(error) }
        video = playback
        return playback
    }

    private func presentMarkdown(_ file: URL, in panel: MediaPreviewPanel) {
        panel.showMessage("Reading Markdown…")
        let read = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.maxMarkdownBytes + 1) ?? Data()
            guard data.count <= Self.maxMarkdownBytes else {
                throw CocoaError(.fileReadTooLarge)
            }
            guard let source = String(data: data, encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            try Task.checkCancellation()
            return try MarkdownPreviewDocument(source: source)
        }
        documentTask = Task { [weak self] in
            let result = await withTaskCancellationHandler { await read.result } onCancel: { read.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.documentTask = nil
            switch result {
            case .success(let document):
                self.panel?.showMedia(MarkdownPreviewView.make(document: document), file: file)
            case .failure(let error):
                self.fail("Could not open the Markdown file. \(error.localizedDescription)")
            }
        }
    }

    private func makePanel() -> MediaPreviewPanel {
        if let panel { return panel }
        let newPanel = MediaPreviewPanel()
        newPanel.delegate = self
        panel = newPanel
        return newPanel
    }

    private func fail(_ message: String) {
        resetTransfer()
        panel?.showMessage(message)
    }

    private func resetTransfer() {
        monitor?.cancel()
        monitor = nil
        documentTask?.cancel()
        documentTask = nil
        transfer?.cancel()
        transfer = nil
        video?.stop()
        video = nil
        panel?.clearMedia()
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }
}
