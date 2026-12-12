import AppKit
import ImageIO

/// Shows original image pixels in a scrollable canvas in the expanded preview.
final class RemotePreviewImageView: NSView {
    private let scroll = NSScrollView()
    private let document = ImageDocument()
    private let canvas = NSImageView()
    private let zoomLabel = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "Loading original image…")
    private var pixels: CGSize = .zero
    private var currentFile: URL?
    private var upgrading = false
    private(set) var decodedEdge = 0
    private var previousViewport: CGSize = .zero
    private var previousBacking: CGFloat = 1
    private var fitsWindow = true
    private(set) var scale: CGFloat = 1

    var imageFrame: CGRect { canvas.frame }
    var scrollOrigin: CGPoint { scroll.contentView.bounds.origin }
    private var viewport: CGSize { scroll.contentView.bounds.size }
    private var backing: CGFloat { window?.backingScaleFactor ?? 1 }
    private var center: CGPoint { CGPoint(x: viewport.width / 2, y: viewport.height / 2) }
    private var hasImage: Bool { pixels.width > 0 && pixels.height > 0 }
    private var canPan: Bool { imageFrame.width > viewport.width || imageFrame.height > viewport.height }

    override var acceptsFirstResponder: Bool { true }

    override init(frame: CGRect) {
        super.init(frame: frame)
        document.owner = self
        scroll.contentView = FlippedClipView()
        scroll.documentView = document
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        canvas.imageScaling = .scaleAxesIndependently
        document.addSubview(canvas)

        let zoomOut = NSButton(title: "−", target: self, action: #selector(zoomOut))
        zoomOut.toolTip = "Zoom out (⌘−)"
        zoomOut.setAccessibilityLabel("Zoom out")
        let zoomIn = NSButton(title: "+", target: self, action: #selector(zoomIn))
        zoomIn.toolTip = "Zoom in (⌘+)"
        zoomIn.setAccessibilityLabel("Zoom in")
        let fit = NSButton(title: "Fit", target: self, action: #selector(fitToWindow))
        fit.toolTip = "Fit to window (⌘0)"
        let actual = NSButton(title: "Actual Size", target: self, action: #selector(actualSize))
        actual.toolTip = "Show at 100% (⌘1)"
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        zoomLabel.alignment = .center
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 11)
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let toolbar = NSStackView(views: [zoomOut, zoomLabel, zoomIn, fit, actual, spacer, status])
        toolbar.spacing = 6

        for view in [toolbar as NSView, scroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            zoomLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 42),
            toolbar.topAnchor.constraint(equalTo: topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    func show(_ image: CGImage, pixels: CGSize, file: URL?) {
        currentFile = file
        upgrading = false
        self.pixels = pixels
        decodedEdge = max(image.width, image.height)
        canvas.animates = false
        canvas.image = NSImage(cgImage: image, size: pixels)
        status.stringValue = "Pinch or ⌘-scroll to zoom · Drag to pan"
        fitToWindow()
    }

    /// Keep the current zoom level and pan position when refinement completes.
    func updateDetail(_ image: CGImage, file: URL) {
        currentFile = file
        if max(image.width, image.height) > decodedEdge {
            decodedEdge = max(image.width, image.height)
            canvas.image = NSImage(cgImage: image, size: pixels)
        }
        loadOriginalIfNeeded()
    }

    func load(_ url: URL, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        currentFile = url
        upgrading = false
        let edge = max(1200, Int(ceil(max(viewport.width, viewport.height) * backing)))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard self != nil else { return }
            let image = Self.decode(url, maxEdge: edge)
            DispatchQueue.main.async {
                guard let self, self.currentFile == url else { return }
                switch image {
                case .still(let frame, let dimensions):
                    self.show(frame, pixels: dimensions, file: url)
                    completion(true)
                    return
                case .animated(let data, let size):
                    self.pixels = size
                    self.decodedEdge = Int(max(size.width, size.height))
                    self.canvas.image = NSImage(data: data)
                    self.canvas.animates = true
                case nil:
                    completion(false)
                    return
                }
                self.status.stringValue = "Pinch or ⌘-scroll to zoom · Drag to pan"
                self.fitToWindow()
                completion(self.canvas.image != nil)
            }
        }
    }

    override func layout() {
        super.layout()
        scroll.layoutSubtreeIfNeeded()
        guard hasImage, viewport.width > 0, viewport.height > 0,
              viewport != previousViewport || backing != previousBacking else { return }
        let oldCenter = CGPoint(x: previousViewport.width / 2, y: previousViewport.height / 2)
        let point = ImageGeometry.normalized(anchor: oldCenter, scroll: scrollOrigin, frame: imageFrame)
        if fitsWindow { scale = ImageGeometry.fit(pixels: pixels, viewport: viewport, backing: backing) }
        layoutImage(keeping: point, at: center)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    @objc func fitToWindow() {
        guard hasImage else { return }
        fitsWindow = true
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = false
        scroll.tile()
        scale = ImageGeometry.fit(pixels: pixels, viewport: viewport, backing: backing)
        layoutImage(keeping: CGPoint(x: 0.5, y: 0.5), at: center)
    }

    @objc func actualSize() { setScale(1) }
    @objc private func zoomIn() { zoom(by: 1.25) }
    @objc private func zoomOut() { zoom(by: 0.8) }

    func zoom(by factor: CGFloat, anchor: CGPoint? = nil) {
        guard factor.isFinite, factor > 0 else { return }
        setScale(scale * factor, anchor: anchor)
    }

    private func setScale(_ value: CGFloat, anchor: CGPoint? = nil) {
        guard hasImage, viewport.width > 0, viewport.height > 0 else { return }
        let anchor = anchor ?? center
        let point = ImageGeometry.normalized(anchor: anchor, scroll: scrollOrigin, frame: imageFrame)
        if fitsWindow {
            fitsWindow = false
            scroll.hasHorizontalScroller = true
            scroll.hasVerticalScroller = true
        }
        let fitScale = ImageGeometry.fit(pixels: pixels, viewport: viewport, backing: backing)
        scale = min(max(16, fitScale), max(min(0.01, fitScale), value))
        layoutImage(keeping: point, at: anchor)
    }

    private func layoutImage(keeping point: CGPoint, at anchor: CGPoint) {
        guard viewport.width > 0, viewport.height > 0 else {
            needsLayout = true
            return
        }
        previousViewport = viewport
        previousBacking = backing
        let frame = ImageGeometry.frame(pixels: pixels, zoom: scale, viewport: viewport, backing: backing)
        document.setFrameSize(CGSize(width: max(viewport.width, frame.width),
                                     height: max(viewport.height, frame.height)))
        canvas.frame = frame
        loadOriginalIfNeeded()
        pan(to: CGPoint(x: frame.minX + point.x * frame.width - anchor.x,
                       y: frame.minY + point.y * frame.height - anchor.y))
        zoomLabel.stringValue = scale < 0.1 ? String(format: "%.1f%%", scale * 100) : "\(Int((scale * 100).rounded()))%"
        window?.invalidateCursorRects(for: document)
    }

    // Geometry always uses source pixels. Replace the fitted bitmap in place
    // when zoom needs more detail so the point under the cursor stays fixed.
    private func loadOriginalIfNeeded() {
        let edge = max(pixels.width, pixels.height)
        guard !upgrading, CGFloat(decodedEdge) < edge, scale * edge > CGFloat(decodedEdge) + 1,
              let url = currentFile else { return }
        upgrading = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard self != nil else { return }
            let original = Self.decode(url, maxEdge: Int(edge))
            DispatchQueue.main.async {
                guard let self, self.currentFile == url else { return }
                self.upgrading = false
                guard case let .still(image, size) = original, size == self.pixels else { return }
                self.decodedEdge = max(image.width, image.height)
                self.canvas.image = NSImage(cgImage: image, size: size)
            }
        }
    }

    func pan(to point: CGPoint) {
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin = point
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers {
        case "+", "=": zoomIn()
        case "-": zoomOut()
        case "0": fitToWindow()
        case "1": actualSize()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    private func zoomAnchor(for event: NSEvent) -> CGPoint {
        let point = scroll.contentView.convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x - scrollOrigin.x, y: point.y - scrollOrigin.y)
    }

    private func toggleActualSize() {
        if fitsWindow { actualSize() } else { fitToWindow() }
    }

    private final class FlippedClipView: NSClipView {
        override var isFlipped: Bool { true }
    }

    private final class ImageDocument: NSView {
        weak var owner: RemotePreviewImageView?
        private var dragStart: CGPoint?
        private var scrollStart: CGPoint = .zero

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            bounds.contains(convert(point, from: superview)) ? self : nil
        }

        override func resetCursorRects() {
            if owner?.canPan == true { addCursorRect(visibleRect, cursor: .openHand) }
        }

        override func mouseDown(with event: NSEvent) {
            guard let owner else { return }
            window?.makeFirstResponder(owner)
            if event.clickCount == 2 { owner.toggleActualSize() }
            guard owner.canPan else { return }
            dragStart = event.locationInWindow
            scrollStart = owner.scrollOrigin
            NSCursor.closedHand.set()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let dragStart else { return }
            let position = event.locationInWindow
            owner?.pan(to: CGPoint(x: scrollStart.x + dragStart.x - position.x,
                                  y: scrollStart.y + position.y - dragStart.y))
        }

        override func mouseUp(with event: NSEvent) {
            if dragStart != nil { NSCursor.openHand.set() }
            dragStart = nil
        }

        override func magnify(with event: NSEvent) {
            owner?.zoom(by: 1 + event.magnification, anchor: owner?.zoomAnchor(for: event))
        }

        override func smartMagnify(with event: NSEvent) {
            owner?.toggleActualSize()
        }

        override func scrollWheel(with event: NSEvent) {
            if event.modifierFlags.contains(.command) {
                owner?.zoom(by: exp(event.scrollingDeltaY * 0.02), anchor: owner?.zoomAnchor(for: event))
            } else {
                super.scrollWheel(with: event)
            }
        }
    }

    private enum DecodedImage {
        case still(CGImage, CGSize)
        case animated(Data, CGSize)
    }

    nonisolated private static func decode(_ url: URL, maxEdge: Int) -> DecodedImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let dimensions = CompactImage.dimensions(of: source) else { return nil }
        if url.pathExtension.lowercased() == "gif", CGImageSourceGetCount(source) > 1,
           let data = try? Data(contentsOf: url) {
            return .animated(data, dimensions)
        }
        return CompactImage.decode(source, pixels: dimensions, maxEdge: maxEdge).map { .still($0, dimensions) }
    }
}

private enum ImageGeometry {
    static func fit(pixels: CGSize, viewport: CGSize, backing: CGFloat) -> CGFloat {
        guard viewport.width > 0, viewport.height > 0 else { return 1 }
        return min(viewport.width / pixels.width, viewport.height / pixels.height) * max(backing, 1)
    }

    static func frame(pixels: CGSize, zoom: CGFloat, viewport: CGSize, backing: CGFloat) -> CGRect {
        let width = pixels.width * zoom / max(backing, 1)
        let height = pixels.height * zoom / max(backing, 1)
        return CGRect(x: max(0, (viewport.width - width) / 2), y: max(0, (viewport.height - height) / 2),
                      width: width, height: height)
    }

    static func normalized(anchor: CGPoint, scroll: CGPoint, frame: CGRect) -> CGPoint {
        guard !frame.isEmpty else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: min(1, max(0, (scroll.x + anchor.x - frame.minX) / frame.width)),
                       y: min(1, max(0, (scroll.y + anchor.y - frame.minY) / frame.height)))
    }
}
