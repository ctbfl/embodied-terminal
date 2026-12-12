import AppKit
import AVFoundation
import ImageIO
import OSLog
import Quartz

/// Presents local media and downloaded SSH media in the same preview.
@MainActor
final class MediaFilePreview: NSObject, NSWindowDelegate {
    static let shared = MediaFilePreview()
    nonisolated static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.embodied.terminal", category: "media-preview")

    private var panel: MediaPreviewPanel?
    private var video: RemotePreviewVideoPlayback?
    private var directory: URL?
    private var transfer: SSHFileTransfer?
    private var monitor: Task<Void, Never>?
    private var documentTask: Task<Void, Never>?
    private var clipboardLookup: Task<Void, Never>?
    private var clipboardValidity: Task<Void, Never>?
    private var clipboardTransfer: SSHFileTransfer?

    struct ClipboardFilePath: Sendable {
        let path: String
        let renderer: FilePreviewRenderer
    }

    private enum LocalPreviewContents: Sendable {
        case media(FilePreviewRenderer)
        case image(CompactImage)
        case markdown(MarkdownPreviewDocument)
        case text(String, code: (language: String, lineStarts: [Int])?)
    }

    private enum PreparedClipboardFile: Sendable {
        case stream(String, SFTPClient.ReadableFile)
        case local(URL, URL, LocalPreviewContents)
    }

    enum LocalFailureMode {
        case report, silent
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

    nonisolated private static func isValidPath(_ path: String) -> Bool {
        path.utf8.count <= 4096 && path.rangeOfCharacter(from: .controlCharacters) == nil
    }

    nonisolated private static func copiedPath(from selection: String) -> String? {
        guard selection.utf8.count <= 8192 else { return nil }
        let path = pathText(from: selection)
        guard !path.isEmpty, isValidPath(path) else { return nil }
        let hasUnsupportedHome = path.hasPrefix("~") && !path.hasPrefix("~/")
        let hasRemoteSpecifier = path.range(of: #"^[^/]+:/"#, options: .regularExpression) != nil
        guard !path.hasSuffix("/"), !path.hasPrefix("file:"), !hasRemoteSpecifier, !hasUnsupportedHome else { return nil }
        return path
    }

    nonisolated static func clipboardFilePath(from selection: String, rules: FilePreviewRules = .init()) -> ClipboardFilePath? {
        guard let path = copiedPath(from: selection),
              let renderer = rules.renderer(forPath: path), renderer != .hidden else { return nil }
        return ClipboardFilePath(path: path, renderer: renderer)
    }

    nonisolated private static func renderer(forLocalFile file: URL, rules: FilePreviewRules) -> FilePreviewRenderer? {
        guard file.isFileURL, file.user == nil, file.password == nil,
              file.port == nil, file.query == nil, file.fragment == nil,
              file.path.hasPrefix("/"), isValidPath(file.path) else { return nil }
        if let host = file.host, !host.isEmpty, host.lowercased() != "localhost" { return nil }
        return rules.renderer(forPath: file.path)
    }

    nonisolated static func explicitLocalURL(from selection: String, rules: FilePreviewRules = .init()) -> URL? {
        // Allow percent encoding of every byte of a 4096-byte path plus its URL prefix.
        guard selection.utf8.count <= 16384 else { return nil }
        let path = pathText(from: selection)
        guard path.prefix(5).lowercased() == "file:", let file = URL(string: path),
              renderer(forLocalFile: file, rules: rules) != nil else { return nil }
        return file
    }

    nonisolated static func mediaLinkURL(from target: String, rules: FilePreviewRules = .init()) -> URL? {
        guard !UntrustedURL.containsUnsafeCharacters(target),
              var components = URLComponents(string: target),
              components.scheme?.lowercased() == "file",
              components.path.hasPrefix("/"),
              !UntrustedURL.containsUnsafeCharacters(components.path) else { return nil }

        // A terminal link can include a document location. Preview the underlying file.
        components.fragment = nil
        let path = components.percentEncodedPath
        if let location = path.range(of: #":[0-9]+(?::[0-9]+)?\z"#, options: .regularExpression) {
            components.percentEncodedPath = String(path[..<location.lowerBound])
        }
        guard let file = components.url, !UntrustedURL.hasUnsafeFileExtension(file),
              renderer(forLocalFile: file, rules: rules) != nil else { return nil }
        return file
    }

    nonisolated static func localURL(from selection: String, workingDirectory: String?, rules: FilePreviewRules = .init()) -> URL? {
        if let file = explicitLocalURL(from: selection, rules: rules) { return file }
        guard let path = copiedPath(from: selection), rules.renderer(forPath: path) != nil else { return nil }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        if path.hasPrefix("~/") { return URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
        guard let workingDirectory, workingDirectory.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: workingDirectory, isDirectory: true)).absoluteURL
    }

    /// Returns false when the path cannot be previewed and the caller should continue.
    @discardableResult
    func showLocal(
        _ file: URL,
        relativeTo window: NSWindow?,
        failureMode: LocalFailureMode = .report,
        anchoredAt anchor: NSPoint? = nil,
        rules: FilePreviewRules = .init()
    ) -> Bool {
        guard let renderer = Self.renderer(forLocalFile: file, rules: rules) else { return false }
        guard renderer != .hidden else { return true }
        do {
            let values = try file.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else {
                if failureMode == .silent { return false }
                showLocalError(file, message: "Choose a regular media file to preview.",
                               relativeTo: window, anchoredAt: anchor)
                return true
            }
            let handle = try FileHandle(forReadingFrom: file)
            try handle.close()
        } catch {
            if failureMode == .silent { return false }
            showLocalError(file, message: "Could not open the local file. \(error.localizedDescription)",
                           relativeTo: window, anchoredAt: anchor)
            return true
        }

        beginLocalPreview(file, relativeTo: window, anchoredAt: anchor)
        present(file, renderer: renderer)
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

    func showLocalError(_ file: URL, message: String, relativeTo window: NSWindow?, anchoredAt anchor: NSPoint?) {
        beginLocalPreview(file, relativeTo: window, anchoredAt: anchor)
        fail(message)
    }

    private func beginLocalPreview(_ file: URL, relativeTo window: NSWindow?, anchoredAt anchor: NSPoint?) {
        let panel = makePanel()
        resetTransfer()
        panel.begin(filename: file.lastPathComponent, destination: "On This Mac",
                    fallbackScreen: window?.screen, anchoredAt: anchor)
    }

    func show(
        path: String, source: SSHFileTransfer.Source, renderer: FilePreviewRenderer,
        relativeTo window: NSWindow?, anchoredAt anchor: NSPoint? = nil
    ) {
        guard renderer != .hidden else { return }
        let panel = makePanel()
        resetTransfer()
        let filename = (path as NSString).lastPathComponent
        let destination = source.displayName
        panel.showLoading()
        panel.begin(filename: filename, destination: destination, fallbackScreen: window?.screen, anchoredAt: anchor)
        guard !renderer.streamsRemotely, let maxBytes = renderer.byteLimit else {
            openRemoteStream(path, source: source, filename: filename, limit: renderer.byteLimit, in: panel)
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
        let transfer = PreviewConnections.take(source)
        self.transfer = transfer
        let firstPage: @MainActor @Sendable (CGImage) -> Void = { [weak self, weak panel] frame in
            guard self?.transfer === transfer else { return }
            panel?.showFirstPage(frame)
        }
        monitor = Task {
            do {
                try await transfer.perform { client in
                    let prefetch = renderer == .pdf ? PDFPreview.prefetch(client: client, transfer: transfer) { frame in
                        Task { @MainActor in firstPage(frame) }
                    } : nil
                    try client.download(path, to: file, maxBytes: maxBytes, prefetch: prefetch,
                                        checkCancellation: transfer.checkCancellation)
                }
                try Task.checkCancellation()
                PreviewConnections.release(transfer, for: source)
                self.transfer = nil
                self.monitor = nil
                present(file, renderer: renderer, origin: .remote(source, path))
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                Self.logger.error("Remote preview transfer failed: \(error.localizedDescription, privacy: .private)")
                fail("Could not download from \(destination). \(error.localizedDescription)")
            }
        }
    }

    private func openRemoteStream(_ path: String, source: SSHFileTransfer.Source, filename: String, limit: Int?, in panel: MediaPreviewPanel) {
        let transfer = SSHFileTransfer(source: source)
        self.transfer = transfer
        monitor = Task { [weak self, weak panel] in
            do {
                let stream = try await RemoteVideoStream.open(path: path, transfer: transfer, limit: limit)
                guard let self, let panel, !Task.isCancelled else {
                    transfer.cancel()
                    return
                }
                self.transfer = nil
                self.monitor = nil
                self.presentRemoteStream(stream, path: path, source: source, filename: filename, in: panel)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.fail("Could not open the remote media. \(error.localizedDescription)")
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
        resetTransfer()
        let panel = makePanel()
        panel.showLoading()
        panel.begin(filename: (selection.path as NSString).lastPathComponent, destination: source.displayName,
                    fallbackScreen: window?.screen)
        let transfer = selection.renderer.streamsRemotely ? SSHFileTransfer(source: source) : PreviewConnections.take(source)
        clipboardTransfer = transfer
        // A slow read must not leave a spinner over a different pane or app.
        clipboardValidity = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled, self?.clipboardTransfer === transfer else { return }
                if !isCurrent() { self?.dismiss(); return }
            }
        }
        let firstPage: @MainActor @Sendable (CGImage) -> Void = { [weak self, weak panel] frame in
            guard self?.clipboardTransfer === transfer, isCurrent() else { return }
            panel?.showFirstPage(frame)
        }
        clipboardLookup = Task { [weak self, weak panel] in
            var unusedDirectory: URL?
            var handedOff = false
            defer {
                if !handedOff { transfer.cancel() }
                if let unusedDirectory { try? FileManager.default.removeItem(at: unusedDirectory) }
                if self?.clipboardTransfer === transfer {
                    self?.clipboardTransfer = nil
                    self?.clipboardLookup = nil
                    self?.clipboardValidity?.cancel()
                    self?.clipboardValidity = nil
                    if !handedOff, panel?.isLoading == true { panel?.close() }
                }
            }

            do {
                let prepared = try await transfer.perform(access: .clipboardPreview) { client in
                    try Self.prepareClipboardFile(selection, source: source, lastShellDirectory: lastShellDirectory,
                                                  client: client, transfer: transfer, firstPage: firstPage)
                }
                switch prepared {
                case let .stream(path, file):
                    let stream = RemoteVideoStream(transfer: transfer, file: file, path: selection.path)
                    guard try await stream.asset.load(.isPlayable), !Task.isCancelled, isCurrent(), let self, let panel,
                          self.clipboardTransfer === transfer else { return }
                    handedOff = true
                    self.presentRemoteStream(stream, path: path, source: source,
                                            filename: (selection.path as NSString).lastPathComponent, in: panel)
                case let .local(folder, file, contents):
                    unusedDirectory = folder
                    guard !Task.isCancelled, isCurrent(), let self, let panel, self.clipboardTransfer === transfer,
                          let view = Self.makePreviewView(file: file, contents: contents) else { return }
                    PreviewConnections.release(transfer, for: source)
                    handedOff = true
                    self.directory = folder
                    unusedDirectory = nil
                    panel.showMedia(view, file: file, supportsImageZoom: selection.renderer == .image)
                }
            } catch SFTPClient.Failure.status(2, _) {
                // Ordinary clipboard text can look like a path that does not exist.
                return
            } catch {
                guard !Task.isCancelled, self?.clipboardTransfer === transfer, isCurrent() else { return }
                panel?.showMessage("Could not load preview. " + error.localizedDescription)
            }
        }
    }

    private nonisolated static func prepareClipboardFile(
        _ selection: ClipboardFilePath, source: SSHFileTransfer.Source, lastShellDirectory: String?,
        client: SFTPClient, transfer: SSHFileTransfer, firstPage: @escaping @MainActor @Sendable (CGImage) -> Void
    ) throws -> PreparedClipboardFile {
        let (path, handle) = try client.openClipboardPreviewFile(selection.path, shellPID: source.shellPID,
                                                               lastShellDirectory: lastShellDirectory)
        if selection.renderer.streamsRemotely {
            if let limit = selection.renderer.byteLimit, handle.size > limit {
                try? client.close(handle)
                throw SFTPClient.Failure.fileTooLarge
            }
            return .stream(path, handle)
        }
        defer { try? client.close(handle) }
        guard let limit = selection.renderer.byteLimit, handle.size <= Int64(limit) else { throw SFTPClient.Failure.fileTooLarge }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("embodied-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let file = folder.appendingPathComponent((selection.path as NSString).lastPathComponent)
            let prefetch = selection.renderer == .pdf ? PDFPreview.prefetch(client: client, transfer: transfer) { frame in
                Task { @MainActor in firstPage(frame) }
            } : nil
            try client.copyPreview(handle, path: path, to: file, prefetch: prefetch, checkCancellation: transfer.checkCancellation)
            try transfer.checkCancellation()
            let contents = try readContents(file, renderer: selection.renderer, origin: .remote(source, path))
            return .local(folder, file, contents)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private static func makePreviewView(file: URL, contents: LocalPreviewContents) -> NSView? {
        switch contents {
        case .image(let preview):
            return CompactImageView(preview, file: file)
        case .markdown(let document):
            return MarkdownPreviewView.make(document: document)
        case let .text(text, code):
            let scroll = PreviewTextScrollView(textInset: CGSize(width: 12, height: 10))
            let view = scroll.textView
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.textColor = .textColor
            view.string = text
            guard let code else { return scroll }
            if text.utf8.count <= CodeSyntaxHighlighter.blockByteLimit {
                scroll.highlight([.init(source: text, language: code.language, location: 0)])
            }
            return CodePreviewView(scrollView: scroll, lineStarts: code.lineStarts)
        case .media(let renderer):
            if renderer == .image {
                guard let image = CGImageSourceCreateWithURL(file as CFURL, nil), CGImageSourceGetCount(image) > 0 else { return nil }
            }
            guard let preview = QLPreviewView(frame: .zero, style: .normal) else { return nil }
            preview.previewItem = file as NSURL
            return preview
        }
    }

    private func presentRemoteStream(
        _ stream: RemoteVideoStream, path: String, source: SSHFileTransfer.Source, filename: String, in panel: MediaPreviewPanel
    ) {
        let playback = makeVideoPlayback()
        let copy = MediaPreviewPanel.RemoteCopy(filename: filename, isAudio: stream.isAudio) { destination in
            try await Self.saveRemoteStream(path, source: source, to: destination)
        }
        panel.showMedia(playback.view, remoteCopy: copy)
        playback.play(stream: stream)
    }

    private nonisolated static func saveRemoteStream(_ path: String, source: SSHFileTransfer.Source, to destination: URL)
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

    func windowWillClose(_ notification: Notification) {
        resetTransfer()
        panel = nil
    }

    func cancelPendingPreview() {
        guard clipboardLookup != nil || monitor != nil || documentTask != nil else { return }
        dismiss()
    }

    func dismiss() {
        cancelClipboardLookup()
        panel?.close()
    }

    private func present(_ file: URL, renderer: FilePreviewRenderer, origin: MarkdownPreviewDocument.Origin? = nil) {
        guard let panel else { return }
        if renderer.readsText || renderer == .pdf || (renderer == .image && file.pathExtension.lowercased() != "gif") {
            presentPreparedFile(file, renderer: renderer, origin: origin ?? .local(file), in: panel)
            return
        }
        if renderer == .video {
            let video = makeVideoPlayback()
            panel.showMedia(video.view, file: file)
            video.play(file: file)
            Self.logger.notice("Starting native video preview")
            return
        }

        guard let preview = Self.makePreviewView(file: file, contents: .media(renderer)) else {
            fail("Quick Look could not open the file.")
            return
        }
        panel.showMedia(preview, file: file, supportsImageZoom: renderer == .image)
        Self.logger.notice("Remote media is ready in Quick Look")
    }

    private func makeVideoPlayback() -> RemotePreviewVideoPlayback {
        let playback = RemotePreviewVideoPlayback()
        playback.onError = { [weak self] error in self?.fail(error) }
        video = playback
        return playback
    }

    private func presentPreparedFile(_ file: URL, renderer: FilePreviewRenderer, origin: MarkdownPreviewDocument.Origin,
                                     in panel: MediaPreviewPanel) {
        if !panel.isLoading { panel.showLoading() }
        let read = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try Self.readContents(file, renderer: renderer, origin: origin)
        }
        documentTask = Task { [weak self] in
            let result = await withTaskCancellationHandler { await read.result } onCancel: { read.cancel() }
            guard !Task.isCancelled, let self else { return }
            self.documentTask = nil
            switch result {
            case .success(let contents):
                if let view = Self.makePreviewView(file: file, contents: contents) {
                    self.panel?.showMedia(view, file: file, supportsImageZoom: renderer == .image)
                } else {
                    self.fail("Could not display the file.")
                }
            case .failure(let error):
                self.fail("Could not open the file. \(error.localizedDescription)")
            }
        }
    }

    private nonisolated static func readContents(_ file: URL, renderer: FilePreviewRenderer,
                                                 origin: MarkdownPreviewDocument.Origin) throws -> LocalPreviewContents {
        if renderer == .pdf, PDFDocument(url: file) == nil { throw CocoaError(.fileReadCorruptFile) }
        if renderer == .image, file.pathExtension.lowercased() != "gif" {
            guard let bitmap = CompactImage(file) else { throw CocoaError(.fileReadCorruptFile) }
            return .image(bitmap)
        }
        guard renderer.readsText, let limit = renderer.byteLimit else { return .media(renderer) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        guard !data.contains(0), let source = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        try Task.checkCancellation()
        if renderer == .markdown { return .markdown(try MarkdownPreviewDocument(source: source, origin: origin)) }
        if renderer == .code, let language = FilePreviewRules.codeLanguage(forPath: file.path) {
            return .text(source, code: (language, CodePreviewLineNumbers.lineStarts(in: source)))
        }
        return .text(source, code: nil)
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
        clipboardValidity?.cancel()
        clipboardValidity = nil
        clipboardLookup?.cancel()
        clipboardLookup = nil
        clipboardTransfer?.cancel()
        clipboardTransfer = nil
    }
}
