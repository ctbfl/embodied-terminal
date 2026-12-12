import AVKit

/// TextKit owns the geometry. An unplayed clip is a single attachment with a
/// lazily drawn play button, not a player or a network request.
final class MarkdownVideoAttachment: NSTextAttachment {
    let source: MarkdownMediaSource
    let name: String
    private(set) var poster: NSImage?
    private(set) var failed = false

    init(source: MarkdownMediaSource, name: String) {
        self.source = source
        self.name = name
        super.init(data: nil, ofType: nil)
        updateImage()
    }

    required init?(coder: NSCoder) { nil }

    func setPoster(_ poster: NSImage) {
        self.poster = poster
        updateImage()
    }

    func setFailed(_ failed: Bool) {
        self.failed = failed
        updateImage()
    }

    private func updateImage() {
        let label = failed ? "Could not play · Click to retry" : name
        let cover = NSImage(size: CGSize(width: 640, height: 360), flipped: false) { [poster] rect in
            NSColor(srgbRed: 0.10, green: 0.12, blue: 0.15, alpha: 1).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12).fill()
            if let poster {
                let scale = min(rect.width / poster.size.width, rect.height / poster.size.height)
                let size = CGSize(width: poster.size.width * scale, height: poster.size.height * scale)
                poster.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                                       width: size.width, height: size.height))
            }
            NSColor.black.withAlphaComponent(0.64).setFill()
            NSBezierPath(ovalIn: CGRect(x: rect.midX - 45, y: rect.midY - 45, width: 90, height: 90)).fill()
            let triangle = NSBezierPath()
            triangle.move(to: CGPoint(x: rect.midX - 12, y: rect.midY - 20))
            triangle.line(to: CGPoint(x: rect.midX + 21, y: rect.midY))
            triangle.line(to: CGPoint(x: rect.midX - 12, y: rect.midY + 20))
            triangle.close()
            NSColor.white.setFill()
            triangle.fill()
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 22, weight: .medium),
                .foregroundColor: NSColor.white, .paragraphStyle: paragraph,
            ]
            let caption = label as NSString
            let width = min(594, ceil(caption.size(withAttributes: attrs).width))
            NSColor.black.withAlphaComponent(0.62).setFill()
            NSBezierPath(roundedRect: CGRect(x: 12, y: 12, width: width + 20, height: 37), xRadius: 7, yRadius: 7).fill()
            caption.draw(in: CGRect(x: 22, y: 15, width: width, height: 30), withAttributes: attrs)
            return true
        }
        cover.cacheMode = .never
        image = cover
    }

    override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect,
                                   glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
        let padding = 2 * (textContainer?.lineFragmentPadding ?? 0)
        let width = min(800, max(1, min(lineFrag.width, textContainer?.containerSize.width ?? lineFrag.width) - padding))
        return CGRect(x: 0, y: 0, width: width, height: width * 9 / 16)
    }
}

/// A single active overlay per document. It scrolls naturally as a subview of
/// the text view and only needs repositioning when the text layout changes.
@MainActor
final class MarkdownVideo {
    private weak var text: NSTextView?
    private let clip: MarkdownVideoAttachment
    private(set) var index: Int
    private(set) var playback: RemotePreviewVideoPlayback?
    private var opening: Task<Void, Never>?
    private let overlay = NSView()
    private let spinner = NSProgressIndicator()
    private var positioning = false
    private(set) var ready = false

    init(text: NSTextView, clip: MarkdownVideoAttachment, index: Int) {
        self.text = text
        self.clip = clip
        self.index = index
    }

    func play() {
        guard let text else { return }
        let playback = RemotePreviewVideoPlayback()
        self.playback = playback
        playback.view.controlsStyle = .inline
        playback.view.autoresizingMask = [.width, .height]
        overlay.addSubview(playback.view)
        spinner.style = .spinning
        spinner.sizeToFit()
        spinner.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        overlay.addSubview(spinner)
        text.addSubview(overlay)
        reposition()
        playback.view.frame = overlay.bounds
        spinner.setFrameOrigin(CGPoint(x: overlay.bounds.midX - spinner.frame.width / 2,
                                       y: overlay.bounds.midY - spinner.frame.height / 2))
        spinner.startAnimation(nil)
        playback.onReady = { [weak self] in
            self?.ready = true
            self?.spinner.stopAnimation(nil)
            self?.spinner.removeFromSuperview()
            self?.checkVisibility()
        }
        playback.onError = { [weak self] message in self?.fail(message) }
        switch clip.source {
        case let .local(url), let .web(url):
            playback.play(url: url)
        case let .remote(source, path):
            let transfer = SSHFileTransfer(source: source)
            opening = Task { [weak self, weak playback] in
                do {
                    let stream = try await RemoteVideoStream.open(path: path, transfer: transfer, access: .clipboardPreview)
                    guard !Task.isCancelled, let self, let playback, self.playback === playback else {
                        stream.cancel()
                        return
                    }
                    playback.play(stream: stream)
                } catch {
                    transfer.cancel()
                    if !Task.isCancelled { self?.fail(error.localizedDescription) }
                }
            }
        case .embedded:
            fail("Embedded video data is unsupported.")
        }
    }

    private func fail(_ message: String) {
        stop()
        clip.setFailed(true)
        guard let storage = text?.textStorage, index < storage.length,
              storage.attribute(.attachment, at: index, effectiveRange: nil) as? MarkdownVideoAttachment === clip else { return }
        storage.addAttribute(.toolTip, value: message, range: NSRange(location: index, length: 1))
    }

    func didReplace(_ range: NSRange) {
        if range.location < index { index += 1 - range.length }
        text?.enclosingScrollView?.needsLayout = true
    }

    func reposition() {
        guard playback != nil, !positioning, let text, let layout = text.layoutManager,
              let container = text.textContainer, let storage = text.textStorage, index < storage.length else { return }
        positioning = true
        defer { positioning = false }
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
        guard glyphs.length > 0 else { return }
        let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
        overlay.frame = rect.offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y)
        checkVisibility()
    }

    func checkVisibility() {
        guard let text, !text.visibleRect.isEmpty, !overlay.frame.isEmpty,
              !text.visibleRect.intersects(overlay.frame) else { return }
        playback?.pause()
    }

    func stop() {
        opening?.cancel()
        opening = nil
        playback?.stop()
        playback?.view.removeFromSuperview()
        playback = nil
        spinner.stopAnimation(nil)
        overlay.removeFromSuperview()
        ready = false
    }

    deinit { opening?.cancel() }
}
