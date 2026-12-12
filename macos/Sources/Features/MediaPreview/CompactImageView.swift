import AppKit
import ImageIO

/// Both decodes read the same ImageIO source. The first finishes on the file
/// reader's queue before the source is handed to the background decoder.
actor CompactImage {
    nonisolated let thumbnail: CGImage
    nonisolated let pixels: CGSize
    private let source: CGImageSource

    func detail(maxEdge: Int) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        return Self.decode(source, pixels: pixels, maxEdge: maxEdge)
    }

    init?(_ url: URL) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let pixels = Self.dimensions(of: source),
              let thumbnail = Self.decode(source, pixels: pixels, maxEdge: 840) else { return nil }
        self.source = source
        self.pixels = pixels
        self.thumbnail = thumbnail
    }

    static func dimensions(of source: CGImageSource) -> CGSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    static func decode(_ source: CGImageSource, pixels: CGSize, maxEdge: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxEdge, Int(max(pixels.width, pixels.height))),
        ] as CFDictionary)
    }
}

/// Keep the first frame visible throughout refinement, including a switch to
/// the zoomable view. A new preview owns a new view even for the same URL.
@MainActor
final class CompactImageView: NSView {
    private let file: URL
    private let pixels: CGSize
    private(set) var bitmap: CGImage
    private var upgrade: Task<Void, Never>?
    private weak var zoomView: RemotePreviewImageView?

    var decodedEdge: Int { max(bitmap.width, bitmap.height) }
    var isRefining: Bool { upgrade != nil }

    init(_ preview: CompactImage, file: URL) {
        self.file = file
        pixels = preview.pixels
        bitmap = preview.thumbnail
        super.init(frame: .zero)
        let edge = min(2560, Int(max(pixels.width, pixels.height)))
        guard decodedEdge < edge else { return }
        upgrade = Task { [weak self] in
            // Let the first frame draw and coalesce fast consecutive copies.
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let detail = await preview.detail(maxEdge: edge)
            guard !Task.isCancelled, let self else { return }
            self.upgrade = nil
            if let detail, max(detail.width, detail.height) > self.decodedEdge {
                self.bitmap = detail
                self.needsDisplay = true
            }
            self.zoomView?.updateDetail(self.bitmap, file: self.file)
        }
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        // Draw directly into the card. An NSImageView sized to the source can
        // enlarge the window or cache a backing-scale copy of the entire file.
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let scale = min(1, bounds.width / pixels.width, bounds.height / pixels.height)
        let size = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        let rect = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                          width: size.width, height: size.height)
        context.saveGState()
        defer { context.restoreGState() }
        context.interpolationQuality = .high
        context.draw(bitmap, in: rect)
    }

    func display(in view: RemotePreviewImageView) {
        zoomView = view
        view.show(bitmap, pixels: pixels, file: isRefining ? nil : file)
    }

    func cancel() {
        upgrade?.cancel()
        upgrade = nil
        zoomView = nil
    }

    deinit { upgrade?.cancel() }
}
