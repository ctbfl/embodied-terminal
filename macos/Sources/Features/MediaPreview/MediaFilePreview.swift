import AppKit
import AVFoundation
import ImageIO
import OSLog
import Quartz
import UniformTypeIdentifiers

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
    private nonisolated static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "aiff"]
    private nonisolated static let mediaExtensions = imageExtensions.union([
        "pdf", "mp4", "mov", "m4v",
    ]).union(markdownExtensions).union(audioExtensions)
    private nonisolated static let maxMarkdownBytes = 4 * 1024 * 1024
    private nonisolated static let maxTextBytes = 1024 * 1024
    private nonisolated static let maxMediaBytes = 100 * 1024 * 1024
    private nonisolated static let textFilenames: Set<String> = ["readme", "makefile", "dockerfile", "license", "changelog", ".gitignore"]
    private nonisolated static let textExtensions: Set<String> = [
        "conf", "log", "mdx", "rs", "svelte", "toml", "ts", "tsx", "vue", "yaml", "yml", "zig",
    ]
    private var panel: MediaPreviewPanel?
    private var video: RemotePreviewVideoPlayback?
    private nonisolated static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]
    private var directory: URL?
    private var transfer: SSHFileTransfer?
    private var monitor: Task<Void, Never>?
    private var documentTask: Task<Void, Never>?
    private var clipboardLookup: Task<Void, Never>?
    private var clipboardTransfer: SSHFileTransfer?

    struct ClipboardFilePath: Sendable {
        enum Kind: Sendable {
            case media, video, markdown, text
        }

        let path: String
        let kind: Kind
        var isAbsolute: Bool { path.hasPrefix("/") }
    }

    private enum LocalPreviewContents: Sendable {
        case media
        case markdown(MarkdownPreviewDocument)
        case text(String)
    }

    private enum PreparedClipboardFile: Sendable {
        case video(String, SFTPClient.ReadableFile)
        case local(URL, URL, LocalPreviewContents)
    }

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

    nonisolated static func clipboardFilePath(from selection: String) -> ClipboardFilePath? {
        let path = pathText(from: selection)
        let hasUnsupportedHome = path.hasPrefix("~") && !path.hasPrefix("~/")
        let hasRemoteSpecifier = path.range(of: #"^[^/]+:/"#, options: .regularExpression) != nil
        guard !path.isEmpty, !path.hasSuffix("/"),
              !hasRemoteSpecifier, !hasUnsupportedHome,
              path.utf8.count <= 4096, path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let ext = (path as NSString).pathExtension.lowercased()
        let filename = (path as NSString).lastPathComponent.lowercased()
        let kind: ClipboardFilePath.Kind
        if videoExtensions.contains(ext) {
            kind = .video
        } else if markdownExtensions.contains(ext) {
            kind = .markdown
        } else if mediaExtensions.contains(ext) {
            kind = .media
        } else if textFilenames.contains(filename) || textExtensions.contains(ext) ||
                    (!ext.isEmpty && UTType(filenameExtension: ext)?.conforms(to: .text) == true) {
            kind = .text
        } else {
            return nil
        }
        return ClipboardFilePath(path: path, kind: kind)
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
        let maxBytes = Self.markdownExtensions.contains(file.pathExtension.lowercased()) ? Self.maxMarkdownBytes : Self.maxMediaBytes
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
                self.presentRemoteVideo(stream, path: path, source: source, filename: filename, in: panel)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.fail("Could not open the remote video. \(error.localizedDescription)")
            }
        }
    }

    func showClipboardFile(
        _ selection: ClipboardFilePath,
        source: SSHFileTransfer.Source,
        lastShellDirectory: String? = nil,
        relativeTo window: NSWindow?,
        isCurrent: @escaping @MainActor () -> Bool
    ) {
        cancelClipboardLookup()
        let transfer = SSHFileTransfer(source: source)
        clipboardTransfer = transfer
        clipboardLookup = Task { [weak self, weak window] in
            var unusedDirectory: URL?
            var streaming = false
            defer {
                if !streaming { transfer.cancel() }
                if let unusedDirectory { try? FileManager.default.removeItem(at: unusedDirectory) }
                if self?.clipboardTransfer === transfer {
                    self?.clipboardTransfer = nil
                    self?.clipboardLookup = nil
                }
            }

            do {
                let prepared = try await transfer.perform { client in
                    try Self.prepareClipboardFile(selection, source: source, lastShellDirectory: lastShellDirectory,
                                                  client: client, checkCancellation: transfer.checkCancellation)
                }
                switch prepared {
                case let .video(path, file):
                    let stream = RemoteVideoStream(transfer: transfer, file: file, path: selection.path)
                    guard try await stream.asset.load(.isPlayable), !Task.isCancelled, isCurrent(), let self else { return }
                    let panel = self.beginClipboardPreview(selection, source: source, relativeTo: window)
                    streaming = true
                    self.presentRemoteVideo(stream, path: path, source: source,
                                            filename: (selection.path as NSString).lastPathComponent, in: panel)
                case let .local(folder, file, contents):
                    unusedDirectory = folder
                    if Self.audioExtensions.contains(file.pathExtension.lowercased()) {
                        guard try await AVURLAsset(url: file).load(.isPlayable) else { return }
                    }
                    guard !Task.isCancelled, isCurrent(), let self,
                          let view = Self.makeClipboardPreviewView(file: file, contents: contents) else { return }
                    let panel = self.beginClipboardPreview(selection, source: source, relativeTo: window)
                    self.directory = folder
                    unusedDirectory = nil
                    panel.showMedia(view, file: file, supportsImageZoom: Self.imageExtensions.contains(file.pathExtension.lowercased()))
                }
            } catch {
                // Ordinary clipboard contents often aren't file paths.
            }
        }
    }

    private nonisolated static func prepareClipboardFile(
        _ selection: ClipboardFilePath, source: SSHFileTransfer.Source, lastShellDirectory: String?,
        client: SFTPClient, checkCancellation: () throws -> Void
    ) throws -> PreparedClipboardFile {
        let shellPID: UInt32? = if case let .pane(_, _, pid) = source { pid } else { nil }
        let (path, handle) = try client.openClipboardPreviewFile(selection.path, shellPID: shellPID,
                                                               lastShellDirectory: lastShellDirectory)
        if selection.kind == .video { return .video(path, handle) }
        defer { try? client.close(handle) }
        let limit = switch selection.kind {
        case .markdown: maxMarkdownBytes
        case .text: maxTextBytes
        default: maxMediaBytes
        }
        guard handle.size <= Int64(limit) else { throw SFTPClient.Failure.fileTooLarge }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("embodied-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let file = folder.appendingPathComponent((selection.path as NSString).lastPathComponent)
            try client.copy(handle, to: file, checkCancellation: checkCancellation)
            let contents: LocalPreviewContents
            switch selection.kind {
            case .markdown: contents = .markdown(try readMarkdown(file))
            case .text:
                let bytes = try Data(contentsOf: file)
                guard !bytes.contains(0), let text = String(data: bytes, encoding: .utf8) else {
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }
                contents = .text(text)
            default: contents = .media
            }
            return .local(folder, file, contents)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func beginClipboardPreview(
        _ selection: ClipboardFilePath, source: SSHFileTransfer.Source, relativeTo window: NSWindow?
    ) -> MediaPreviewPanel {
        clipboardLookup = nil
        clipboardTransfer = nil
        let panel = makePanel()
        resetTransfer()
        panel.begin(filename: (selection.path as NSString).lastPathComponent, destination: source.displayName,
                    fallbackScreen: window?.screen)
        return panel
    }

    private static func makeClipboardPreviewView(file: URL, contents: LocalPreviewContents) -> NSView? {
        switch contents {
        case .markdown(let document):
            return MarkdownPreviewView.make(document: document)
        case .text(let text):
            let scroll = NSTextView.scrollableTextView()
            guard let view = scroll.documentView as? NSTextView else { return nil }
            scroll.drawsBackground = true
            scroll.backgroundColor = .textBackgroundColor
            view.isEditable = false
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.textColor = .textColor
            view.backgroundColor = .textBackgroundColor
            view.textContainerInset = NSSize(width: 12, height: 10)
            view.string = text
            return scroll
        case .media:
            if imageExtensions.contains(file.pathExtension.lowercased()) {
                guard let image = CGImageSourceCreateWithURL(file as CFURL, nil), CGImageSourceGetCount(image) > 0 else { return nil }
            }
            if file.pathExtension.lowercased() == "pdf", PDFDocument(url: file) == nil { return nil }
            guard let preview = QLPreviewView(frame: .zero, style: .normal) else { return nil }
            preview.previewItem = file as NSURL
            return preview
        }
    }

    private func presentRemoteVideo(
        _ stream: RemoteVideoStream, path: String, source: SSHFileTransfer.Source, filename: String, in panel: MediaPreviewPanel
    ) {
        let playback = makeVideoPlayback()
        let copy = MediaPreviewPanel.RemoteCopy(filename: filename) { destination in
            try await Self.saveRemoteVideo(path, source: source, to: destination)
        }
        panel.showMedia(playback.view, remoteCopy: copy)
        playback.play(stream: stream)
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
        cancelClipboardLookup()
        guard monitor != nil || documentTask != nil else { return }
        dismiss()
    }

    func dismiss() {
        cancelClipboardLookup()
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
            return try Self.readMarkdown(file)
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

    private nonisolated static func readMarkdown(_ file: URL) throws -> MarkdownPreviewDocument {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxMarkdownBytes + 1) ?? Data()
        guard data.count <= maxMarkdownBytes else { throw CocoaError(.fileReadTooLarge) }
        guard let source = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        try Task.checkCancellation()
        return try MarkdownPreviewDocument(source: source)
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
        cancelClipboardLookup()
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

    private func cancelClipboardLookup() {
        clipboardLookup?.cancel()
        clipboardLookup = nil
        clipboardTransfer?.cancel()
        clipboardTransfer = nil
    }
}
