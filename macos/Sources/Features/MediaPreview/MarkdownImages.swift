import AppKit
import ImageIO

/// A downloaded Markdown file lives in a scratch folder. References belong to
/// the original document, including when they point to an absolute remote path.
enum MarkdownImageSource: Hashable, Sendable {
    case local(URL)
    case remote(SSHFileTransfer.Source, String)
    case web(URL)
    case embedded(URL)

    // GitHub READMEs often use a standalone img tag to request a width.
    // Accept only the tag identified by Foundation as HTML, never HTML in code.
    static func htmlImage(_ text: String) -> (url: URL, alt: String)? {
        let tag = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tag.utf8.count <= 16384, tag.prefix(4).lowercased() == "<img", tag.last == ">",
              !tag.dropFirst().contains("<") else { return nil }
        let xml = tag.hasSuffix("/>") ? tag : String(tag.dropLast()) + "/>"
        guard let element = try? XMLDocument(xmlString: xml, options: .nodeLoadExternalEntitiesNever).rootElement(),
              element.name?.lowercased() == "img",
              let src = element.attribute(forName: "src")?.stringValue, let url = URL(string: src) else { return nil }
        return (url, element.attribute(forName: "alt")?.stringValue ?? "")
    }

    static func resolve(_ url: URL, in origin: MarkdownPreviewDocument.Origin?) -> Self? {
        let scheme = url.scheme?.lowercased()
        guard url.user == nil, url.password == nil else { return nil }
        if scheme == "https" || scheme == "http" {
            guard let host = url.host, !host.isEmpty else { return nil }
            return .web(url)
        }
        if scheme == "data" {
            guard url.absoluteString.prefix(11).lowercased() == "data:image/" else { return nil }
            return .embedded(url)
        }
        guard scheme == nil || scheme == "file", let origin,
              url.host == nil || url.host == "" || (scheme == "file" && url.host?.lowercased() == "localhost"),
              url.port == nil, !url.absoluteString.hasPrefix("//"),
              let path = url.path(percentEncoded: true).removingPercentEncoding,
              !path.isEmpty, !path.hasPrefix("//"), !path.hasSuffix("/"), path.utf8.count <= 4096,
              path.rangeOfCharacter(from: .controlCharacters) == nil,
              scheme == nil || path.hasPrefix("/") else { return nil }
        switch origin {
        case let .local(document):
            let name = path.hasPrefix("~/") ? (path as NSString).expandingTildeInPath : path
            return .local(URL(fileURLWithPath: name, relativeTo: document.deletingLastPathComponent()).absoluteURL)
        case let .remote(source, document):
            if path.hasPrefix("/") || path.hasPrefix("~/") { return .remote(source, path) }
            let directory = (document as NSString).deletingLastPathComponent
            let joined = (directory as NSString).appendingPathComponent(path)
            guard joined.hasPrefix("/"), joined.utf8.count <= 4096 else { return nil }
            return .remote(source, joined)
        }
    }

    static let maxBytes = 32 * 1024 * 1024
    static let maxPixels = 1600

    @MainActor
    func load(maxBytes: Int, maxEdge: Int) async throws -> CGImage {
        switch self {
        case let .remote(source, path):
            let transfer = PreviewConnections.take(source)
            do {
                let frame = try await withTaskCancellationHandler {
                    try await transfer.perform(access: .clipboardPreview) { client in
                        try Self.remoteImage(client: client, path: path, maxBytes: maxBytes, maxEdge: maxEdge,
                                             check: transfer.checkCancellation)
                    }
                } onCancel: { transfer.cancel() }
                PreviewConnections.release(transfer, for: source)
                return frame
            } catch {
                transfer.cancel()
                throw error
            }
        default:
            let task = Task.detached(priority: .userInitiated) { [self] in
                let data = try await bytes(maxBytes: maxBytes)
                try Task.checkCancellation()
                return try Self.thumbnail(data, maxEdge: maxEdge)
            }
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        }
    }

    static func remoteImage(client: SFTPClient, path: String, maxBytes: Int, maxEdge: Int,
                            check: () throws -> Void) throws -> CGImage {
        let full = path.hasPrefix("~/") ? try client.realPath(".") + "/" + path.dropFirst(2) : path
        let resolved = try client.realPath(full)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let local = folder.appendingPathComponent("image")
        try client.download(resolved, to: local, maxBytes: maxBytes, checkCancellation: check)
        try check()
        return try thumbnail(Data(contentsOf: local, options: .mappedIfSafe), maxEdge: maxEdge)
    }

    private func bytes(maxBytes: Int) async throws -> Data {
        try Task.checkCancellation()
        switch self {
        case let .local(url):
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= maxBytes else {
                throw CocoaError(.fileReadTooLarge)
            }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: maxBytes + 1), data.count <= maxBytes else {
                throw CocoaError(.fileReadTooLarge)
            }
            return data
        case let .embedded(url):
            let text = url.absoluteString
            guard let comma = text.firstIndex(of: ","), text[..<comma].lowercased().hasSuffix(";base64"),
                  let data = Data(base64Encoded: String(text[text.index(after: comma)...])), data.count <= maxBytes else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return data
        case let .web(url):
            // Only reached on an explicit click. Don't share the user's browsing session.
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForResource = 20
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let (stream, response) = try await session.bytes(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  response.expectedContentLength <= maxBytes else { throw URLError(.badServerResponse) }
            var data = Data()
            for try await byte in stream {
                guard data.count < maxBytes else { throw CocoaError(.fileReadTooLarge) }
                data.append(byte)
            }
            return data
        case .remote: throw CocoaError(.fileReadUnsupportedScheme)
        }
    }

    static func thumbnail(_ data: Data, maxEdge: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0, width <= 100_000_000 / height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: min(maxEdge, max(width, height)),
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }
}

/// Image references start out as selectable alt text. Keep the original UTF-16
/// positions so asynchronously applied syntax colors follow any replacements.
@MainActor
final class MarkdownImageLoader: NSObject, NSTextViewDelegate {
    typealias Load = @MainActor (MarkdownImageSource, Int) async throws -> CGImage
    private static let marker = NSAttributedString.Key("EmbodiedMarkdownImage")
    private static let scheme = "embodied-markdown-image"
    private weak var textView: NSTextView?
    private let automatic: Bool
    private let load: Load
    private var sources: [MarkdownImageSource] = []
    private var occurrences: [Int] = []
    private var indices: [MarkdownImageSource: Int] = [:]
    private var ranges: [Int: [NSRange]] = [:]
    private var replacements: [NSRange] = []
    private var pending: [Int] = []
    private var active: Int?
    private var work: Task<Void, Never>?
    private var remainingPixels = 16_000_000
    private(set) var isLoading = false

    init(automatic: Bool, load: @escaping Load = { try await $0.load(maxBytes: MarkdownImageSource.maxBytes, maxEdge: $1) }) {
        self.automatic = automatic
        self.load = load
    }

    deinit { work?.cancel() }

    func placeholder(for url: URL, alt: String, origin: MarkdownPreviewDocument.Origin?,
                     attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let name = alt.isEmpty || alt == "\u{FFFC}" ? "Image" : alt
        guard occurrences.count < 256, let source = MarkdownImageSource.resolve(url, in: origin),
              indices[source] != nil || sources.count < 64 else {
            return NSAttributedString(string: name, attributes: attributes)
        }
        let id = indices[source] ?? sources.count
        if id == sources.count {
            indices[source] = id
            sources.append(source)
        }
        var style = attributes
        style[Self.marker] = occurrences.count
        occurrences.append(id)
        style[.toolTip] = name
        if case let .web(address) = source, !automatic {
            style[.link] = URL(string: "\(Self.scheme)://load/\(id)")
            return NSAttributedString(string: "Load image from \(address.host ?? "web") · \(name)", attributes: style)
        }
        return NSAttributedString(string: name, attributes: style)
    }

    func start(in view: NSTextView) {
        guard !sources.isEmpty, let storage = view.textStorage else { return }
        textView = view
        view.delegate = self
        storage.enumerateAttribute(Self.marker, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let index = value as? Int { ranges[occurrences[index], default: []].append(range) }
        }
        for id in sources.indices where ranges[id] != nil {
            if case .web = sources[id], !automatic { continue }
            pending.append(id)
        }
        runQueue()
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let url = link as? URL, url.scheme == Self.scheme,
              url.host == "load", let id = Int(url.lastPathComponent), sources.indices.contains(id),
              ranges[id] != nil else { return false }
        if id != active && !pending.contains(id) { pending.insert(id, at: 0) }
        runQueue()
        return true
    }

    func currentOffset(_ original: Int) -> Int {
        replacements.reduce(original) { $1.location < original ? $0 + 1 - $1.length : $0 }
    }

    private func runQueue() {
        guard !isLoading, !pending.isEmpty else { return }
        isLoading = true
        work = Task { [weak self, load] in
            defer {
                self?.isLoading = false
                self?.active = nil
            }
            while let id = self?.pending.first, !Task.isCancelled {
                self?.pending.removeFirst()
                self?.active = id
                guard let source = self?.sources[id], let budget = self?.remainingPixels, budget >= 256 * 256 else { break }
                // Reserve pixels for the rest of a multi-figure report instead
                // of exhausting the document budget with the first few plots.
                let remaining = 1 + (self?.pending.count ?? 0)
                let edge = min(MarkdownImageSource.maxPixels, Int(Double(budget / remaining).squareRoot()))
                do {
                    let frame = try await load(source, edge)
                    guard !Task.isCancelled else { return }
                    self?.install(frame, id: id)
                } catch {
                    // Keep the alt text visible. A failed web request can be retried.
                    if !Task.isCancelled { self?.makeRetryable(id: id) }
                }
            }
        }
    }

    private func makeRetryable(id: Int) {
        guard case .web = sources[id], let storage = textView?.textStorage, let url = URL(string: "\(Self.scheme)://load/\(id)") else { return }
        for range in ranges[id] ?? [] {
            let current = NSRange(location: currentOffset(range.location), length: range.length)
            storage.addAttribute(.link, value: url, range: current)
        }
    }

    private func install(_ frame: CGImage, id: Int) {
        guard let storage = textView?.textStorage, let positions = ranges.removeValue(forKey: id) else { return }
        remainingPixels -= frame.width * frame.height
        let image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
        storage.beginEditing()
        defer { storage.endEditing() }
        for original in positions.reversed() {
            let range = NSRange(location: currentOffset(original.location), length: original.length)
            let attachment = MarkdownImageAttachment(data: nil, ofType: nil)
            attachment.image = image
            var style = storage.attributes(at: range.location, effectiveRange: nil)
            style.removeValue(forKey: Self.marker)
            if (style[.link] as? URL)?.scheme == Self.scheme { style.removeValue(forKey: .link) }
            let item = NSMutableAttributedString(attachment: attachment)
            item.addAttributes(style, range: NSRange(location: 0, length: item.length))
            storage.replaceCharacters(in: range, with: item)
            replacements.append(original)
        }
    }
}

final class MarkdownImageAttachment: NSTextAttachment {
    override func attachmentBounds(
        for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect,
        glyphPosition position: CGPoint, characterIndex charIndex: Int
    ) -> CGRect {
        guard let image, image.size.width > 0 else { return .zero }
        let inset = 2 * (textContainer?.lineFragmentPadding ?? 0)
        let width = min(lineFrag.width, textContainer?.containerSize.width ?? lineFrag.width)
        let scale = min(1, max(1, width - inset) / image.size.width)
        return CGRect(x: 0, y: 0, width: image.size.width * scale, height: image.size.height * scale)
    }
}
