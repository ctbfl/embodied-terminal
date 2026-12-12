import AppKit

@MainActor
final class PreviewTextScrollView: NSScrollView {
    // Native Markdown tables and block backgrounds use TextKit 1.
    let textView = NSTextView(usingTextLayoutManager: false)
    var didScroll: (() -> Void)?
    var layoutTask: Task<Void, Never>?
    var markdownImages: MarkdownImageLoader?
    private var highlightTask: Task<Void, Never>?

    init(textInset: CGSize) {
        super.init(frame: .zero)
        drawsBackground = true
        backgroundColor = .textBackgroundColor
        hasVerticalScroller = true
        autohidesScrollers = true
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.autoresizingMask = [.width]
        textView.isVerticallyResizable = true
        textView.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.isEditable = false
        textView.isSelectable = true
        textView.textContainerInset = textInset
        documentView = textView
    }

    required init?(coder: NSCoder) { return nil }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        didScroll?()
    }

    func highlight(_ blocks: [CodeSyntaxHighlighter.Block]) {
        highlightTask?.cancel()
        guard !blocks.isEmpty else { return }
        highlightTask = Task { [weak textView, weak markdownImages] in
            for block in blocks {
                guard !Task.isCancelled, textView != nil else { return }
                let tints = await CodeSyntaxHighlighter.tints(for: block.source, language: block.language)
                guard !Task.isCancelled, let storage = textView?.textStorage else { return }
                guard !tints.isEmpty else { continue }
                let start = markdownImages?.currentOffset(block.location) ?? block.location
                storage.beginEditing()
                for tint in tints {
                    let range = NSRange(location: start + tint.range.location, length: tint.range.length)
                    storage.addAttribute(.foregroundColor, value: tint.color, range: range)
                }
                storage.endEditing()
            }
        }
    }

    deinit {
        layoutTask?.cancel()
        highlightTask?.cancel()
    }
}

@MainActor
final class CodePreviewView: NSView {
    private let gutter: CodePreviewLineNumbers
    private let gutterWidth: NSLayoutConstraint

    init(scrollView: PreviewTextScrollView, lineStarts: [Int]) {
        let gutter = CodePreviewLineNumbers(scrollView: scrollView, lineStarts: lineStarts)
        self.gutter = gutter
        gutterWidth = gutter.widthAnchor.constraint(equalToConstant: 0)
        super.init(frame: .zero)

        // Keep the line numbers beside the scroll view so the text remains
        // in its own clip view when the gutter opens and closes.
        gutter.isHidden = true
        gutter.translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(gutter)
        addSubview(scrollView)
        NSLayoutConstraint.activate([
            gutter.leadingAnchor.constraint(equalTo: leadingAnchor),
            gutter.topAnchor.constraint(equalTo: topAnchor),
            gutter.bottomAnchor.constraint(equalTo: bottomAnchor),
            gutterWidth,
            scrollView.leadingAnchor.constraint(equalTo: gutter.trailingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        scrollView.didScroll = { [weak gutter] in
            guard let gutter, !gutter.isHidden else { return }
            gutter.needsDisplay = true
        }
    }

    required init?(coder: NSCoder) { return nil }

    func setExpanded(_ expanded: Bool) {
        gutter.isHidden = !expanded
        gutterWidth.constant = expanded ? gutter.preferredWidth : 0
    }
}

final class CodePreviewLineNumbers: NSView {
    private weak var scrollView: PreviewTextScrollView?
    private let lineStarts: [Int]
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

    init(scrollView: PreviewTextScrollView, lineStarts: [Int]) {
        self.scrollView = scrollView
        self.lineStarts = lineStarts
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { return nil }

    var preferredWidth: CGFloat {
        let digits = String(lineStarts.count).count
        let labelWidth = (String(repeating: "0", count: digits) as NSString).size(withAttributes: [.font: font]).width
        return max(18, ceil(labelWidth) + 8)
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func scrollWheel(with event: NSEvent) {
        scrollView?.scrollWheel(with: event)
    }

    nonisolated static func lineStarts(in source: String) -> [Int] {
        let text = source as NSString
        var positions = [0]
        let range = NSRange(location: 0, length: text.length)
        text.enumerateSubstrings(in: range, options: [.byLines, .substringNotRequired]) { _, line, enclosing, _ in
            if NSMaxRange(enclosing) > NSMaxRange(line) { positions.append(NSMaxRange(enclosing)) }
        }
        return positions
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.intersection(bounds).fill()

        guard let textView = scrollView?.textView,
              let layout = textView.layoutManager, let container = textView.textContainer else { return }
        let origin = textView.textContainerOrigin
        let visibleText = textView.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layout.glyphRange(forBoundingRect: visibleText, in: container)
        layout.enumerateLineFragments(forGlyphRange: glyphs) { fragment, _, _, range, _ in
            let character = layout.characterIndexForGlyph(at: range.location)
            guard let number = self.lineNumber(startingAt: character) else { return }
            let baseline = origin.y + fragment.minY + layout.location(forGlyphAt: range.location).y
            self.draw(number, at: self.convert(NSPoint(x: 0, y: baseline), from: textView).y)
        }

        // TextKit has no glyph for the empty line after the final newline.
        if layout.extraLineFragmentTextContainer === container,
           lineStarts.last == (textView.textStorage?.length ?? 0),
           visibleText.intersects(layout.extraLineFragmentRect) {
            let codeFont = textView.font ?? font
            let baseline = origin.y + layout.extraLineFragmentRect.minY + layout.defaultBaselineOffset(for: codeFont)
            draw(lineStarts.count, at: convert(NSPoint(x: 0, y: baseline), from: textView).y)
        }
    }

    private func lineNumber(startingAt character: Int) -> Int? {
        var lower = 0
        var upper = lineStarts.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if lineStarts[middle] == character { return middle + 1 }
            if lineStarts[middle] < character { lower = middle + 1 } else { upper = middle }
        }
        return nil
    }

    private func draw(_ line: Int, at baseline: CGFloat) {
        let label = String(line) as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
        let width = label.size(withAttributes: attributes).width
        label.draw(at: NSPoint(x: bounds.maxX - 3 - width, y: floor(baseline - font.ascender)), withAttributes: attributes)
    }
}
