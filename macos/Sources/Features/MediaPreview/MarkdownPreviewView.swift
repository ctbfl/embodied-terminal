import AppKit

@MainActor
enum MarkdownPreviewView {
    private struct FormulaImageKey: Hashable {
        let latex: String
        let fontSize: CGFloat
        let inline: Bool
    }
    private typealias FormulaImage = (image: NSImage, descent: CGFloat)

    private static let blockBackground = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor(srgbRed: dark ? 0.15 : 0.96, green: dark ? 0.17 : 0.97, blue: dark ? 0.20 : 0.98, alpha: 1)
    }

    static func make(document: MarkdownPreviewDocument,
                     automaticWebImages: Bool = UserDefaults.ghostty.bool(forKey: RemotePreviewSettings.webImagesKey)) -> NSScrollView {
        let scroll = PreviewTextScrollView(textInset: CGSize(width: 14, height: 10))
        let loader = MarkdownImageLoader(automatic: automaticWebImages)
        scroll.markdownImages = loader
        let layout = Layout(document, loader: loader)

        func finish(_ scroll: PreviewTextScrollView) {
            layout.appendTable()
            scroll.markdownOrigin = document.origin
            scroll.textView.delegate = scroll
            // TextKit 1 can leave table attachments unmeasured on the first
            // compact layout. Only video documents need contiguous geometry.
            if layout.hasVideo { scroll.textView.layoutManager?.allowsNonContiguousLayout = false }
            scroll.textView.textStorage?.setAttributedString(layout.result)
            loader.start(in: scroll.textView)
            scroll.highlight(layout.highlights)
        }

        if layout.advance() {
            finish(scroll)
        } else {
            // Give AppKit regular opportunities to handle keystrokes while
            // assembling long documents, especially ones with many equations.
            scroll.textView.string = "Formatting Markdown…"
            scroll.layoutTask = Task { [weak scroll] in
                repeat {
                    try? await Task.sleep(for: .milliseconds(1))
                    guard !Task.isCancelled, scroll != nil else { return }
                } while !layout.advance()
                if let scroll { finish(scroll) }
            }
        }
        return scroll
    }

    static func attributedText(for document: MarkdownPreviewDocument) -> NSAttributedString {
        let layout = Layout(document, loader: MarkdownImageLoader(automatic: false))
        while !layout.advance() {}
        layout.appendTable()
        return layout.result
    }

    @MainActor
    private final class Layout {
        let document: MarkdownPreviewDocument
        let loader: MarkdownImageLoader
        var runs: AttributedString.Runs.Iterator

        init(_ document: MarkdownPreviewDocument, loader: MarkdownImageLoader) {
            self.document = document
            self.loader = loader
            runs = document.text.runs.makeIterator()
        }

        func advance() -> Bool {
            let deadline = ContinuousClock.now + .milliseconds(5)
            var count = 0
            while let run = runs.next() {
                append(run)
                count += 1
                if count.isMultiple(of: 16), ContinuousClock.now >= deadline { return false }
            }
            return true
        }

        let result = NSMutableAttributedString()
        var previousBlock: Int?
        var previousListItem: Int?
        var endsWithNewline = false
        var images: [FormulaImageKey: FormulaImage] = [:]
        var table: MarkdownPreviewTable?
        var highlights: [CodeSyntaxHighlighter.Block] = []
        var highlightBudget = 128 * 1024
        var hasVideo = false
        private struct StyleKey: Hashable {
            let kinds: [PresentationIntent.Kind]
            let inline: InlinePresentationIntent?
        }
        private var styles: [StyleKey: [NSAttributedString.Key: Any]] = [:]

        private func attributes(for components: [PresentationIntent.IntentType], inline: InlinePresentationIntent?,
                                link: URL?) -> [NSAttributedString.Key: Any] {
            let key = StyleKey(kinds: components.map(\.kind), inline: inline)
            var attributes: [NSAttributedString.Key: Any]
            if let cached = styles[key] {
                attributes = cached
            } else {
                attributes = style(for: components.first?.kind, components: components, inline: inline)
                // TextKit uses a distinct NSTextBlock for each fenced code block.
                if case .codeBlock = components.first?.kind { return attributes }
                if styles.count < 128 { styles[key] = attributes }
            }
            if let link, ["https", "http", "mailto"].contains(link.scheme?.lowercased() ?? "") ||
                (MarkdownVideoReference.isMP4(link) && MarkdownMediaSource.resolve(link, in: document.origin) != nil) {
                attributes[.link] = link
            }
            return attributes
        }

        func appendTable() {
            guard let finished = table else { return }
            if result.length > 0 && !endsWithNewline {
                result.append(NSAttributedString(string: "\n"))
            }
            finished.append(to: result, headerBackground: blockBackground)
            table = nil
            previousBlock = nil
            endsWithNewline = true
        }

        func append(_ run: AttributedString.Runs.Run) {
            var text = String(document.text[run.range].characters)
            var imageURL = run.imageURL
            if let intent = run.inlinePresentationIntent, intent.contains(.inlineHTML) || intent.contains(.blockHTML),
               let html = MarkdownMediaSource.htmlImage(text) {
                text = html.alt
                imageURL = html.url
            }
            let components = run.presentationIntent?.components ?? []
            let block = components.first
            let attributes = attributes(for: components, inline: run.inlinePresentationIntent, link: run.link)
            if let position = MarkdownPreviewTable.Position(components) {
                if table?.id != position.tableID {
                    appendTable()
                    table = MarkdownPreviewTable(position: position)
                }
                if let cell = table?.cell(at: position) {
                    appendContent(text, imageURL: imageURL, to: cell, attributes: attributes)
                }
                return
            }

            appendTable()
            let blockChanged = block?.identity != previousBlock
            if result.length > 0, blockChanged, !endsWithNewline {
                result.append(NSAttributedString(string: "\n"))
            }
            previousBlock = block?.identity

            if blockChanged, let label = listLabel(for: components, previous: &previousListItem) {
                result.append(NSAttributedString(string: label, attributes: attributes))
            }
            if case let .codeBlock(languageHint) = block?.kind {
                let bytes = text.utf8.count
                if let language = languageHint?.split(whereSeparator: \.isWhitespace).first,
                   bytes <= min(CodeSyntaxHighlighter.blockByteLimit, highlightBudget), highlights.count < 32 {
                    highlights.append(.init(source: text, language: language.lowercased(), location: result.length))
                    highlightBudget -= bytes
                }
                result.append(NSAttributedString(string: text, attributes: attributes))
            } else {
                appendContent(text, imageURL: imageURL, to: result, attributes: attributes)
            }
            endsWithNewline = text.hasSuffix("\n")
        }

        private func appendContent(_ text: String, imageURL: URL?, to target: NSMutableAttributedString,
                                   attributes: [NSAttributedString.Key: Any]) {
            if let imageURL, document.videos[imageURL] != nil || MarkdownVideoReference.isMP4(imageURL) {
                let reference = document.videos[imageURL] ?? MarkdownVideoReference(url: imageURL, poster: nil)
                guard MarkdownVideoReference.isMP4(reference.url),
                      let source = MarkdownMediaSource.resolve(reference.url, in: document.origin) else {
                    var style = attributes
                    if ["https", "http"].contains(reference.url.scheme?.lowercased() ?? "") { style[.link] = reference.url }
                    target.append(NSAttributedString(string: reference.url.absoluteString, attributes: style))
                    return
                }
                hasVideo = true
                let clip = MarkdownVideoAttachment(source: source, name: reference.url.lastPathComponent)
                let item = NSMutableAttributedString(attachment: clip)
                item.addAttributes(attributes, range: NSRange(location: 0, length: 1))
                if let poster = reference.poster, !MarkdownVideoReference.isMP4(poster) {
                    loader.registerPoster(poster, origin: document.origin, on: item)
                }
                target.append(item)
            } else if let imageURL {
                target.append(loader.placeholder(for: imageURL, alt: text, origin: document.origin, attributes: attributes))
            } else if document.formulas.isEmpty {
                target.append(NSAttributedString(string: text, attributes: attributes))
            } else {
                appendSegments(text, to: target, document: document, attributes: attributes, images: &images)
            }
        }
    }

    private static func appendSegments(
        _ text: String, to result: NSMutableAttributedString, document: MarkdownPreviewDocument,
        attributes: [NSAttributedString.Key: Any], images: inout [FormulaImageKey: FormulaImage]
    ) {
        for segment in document.segments(for: text) {
            switch segment {
            case .text(let content):
                result.append(NSAttributedString(string: String(content), attributes: attributes))
            case .formula(let formula):
                result.append(attributedFormula(formula, style: attributes, images: &images))
            }
        }
    }

    private static func attributedFormula(
        _ formula: MarkdownPreviewDocument.Formula, style: [NSAttributedString.Key: Any], images: inout [FormulaImageKey: FormulaImage]
    ) -> NSAttributedString {
        let font = style[.font] as? NSFont ?? .systemFont(ofSize: 14)
        let key = FormulaImageKey(latex: formula.latex, fontSize: formula.inline ? font.pointSize : 17, inline: formula.inline)
        var attributes = style
        if !formula.inline {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.paragraphSpacing = 6
            attributes[.paragraphStyle] = paragraph
        }

        guard let render = images[key] ?? (try? MathPreview.renderAdaptive(key.latex, fontSize: key.fontSize, inline: key.inline)) else {
            attributes[.font] = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular)
            return NSAttributedString(string: formula.source, attributes: attributes)
        }
        images[key] = render
        let attachment = FormulaAttachment(data: nil, ofType: nil)
        attachment.image = render.image
        if formula.inline { attachment.verticalOffset = -render.descent }
        let text = NSMutableAttributedString(attachment: attachment)
        text.addAttributes(attributes, range: NSRange(location: 0, length: text.length))
        return text
    }

    private static func listLabel(for components: [PresentationIntent.IntentType], previous: inout Int?) -> String? {
        guard let item = components.first(where: {
            if case .listItem = $0.kind { return true }
            return false
        }), case let .listItem(ordinal) = item.kind else {
            previous = nil
            return nil
        }
        guard previous != item.identity else { return nil }
        previous = item.identity
        let parents = components.drop(while: { $0.identity != item.identity })
        if case .orderedList = parents.dropFirst().first?.kind { return "\(ordinal).  " }
        return "•  "
    }

    private static func style(
        for kind: PresentationIntent.Kind?, components: [PresentationIntent.IntentType],
        inline: InlinePresentationIntent?
    ) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2
        paragraph.paragraphSpacing = 6
        var font = NSFont.systemFont(ofSize: 14)

        switch kind {
        case let .header(level):
            font = .systemFont(ofSize: max(15, 26 - CGFloat(level) * 3), weight: .semibold)
            paragraph.paragraphSpacingBefore = 9
        case .codeBlock:
            font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            let background = NSTextBlock()
            background.backgroundColor = blockBackground
            background.setContentWidth(100, type: .percentage)
            background.setWidth(8, type: .absolute, for: .padding)
            background.setWidth(4, type: .absolute, for: .margin)
            paragraph.textBlocks = [background]
            paragraph.defaultTabInterval = 4 * (" " as NSString).size(withAttributes: [.font: font]).width
            paragraph.paragraphSpacing = 0
            paragraph.lineBreakMode = .byCharWrapping
        case .tableCell:
            font = .systemFont(ofSize: 13)
        default:
            break
        }
        for component in components {
            switch component.kind {
            case .blockQuote:
                paragraph.headIndent += 12
                paragraph.firstLineHeadIndent += 12
            case .orderedList, .unorderedList:
                paragraph.headIndent += 18
                paragraph.firstLineHeadIndent += 8
                paragraph.paragraphSpacing = 3
            case .tableHeaderRow:
                font = .systemFont(ofSize: 13, weight: .semibold)
            default:
                break
            }
        }

        if inline?.contains(.code) == true { font = .monospacedSystemFont(ofSize: 13, weight: .regular) }
        if inline?.contains(.stronglyEmphasized) == true { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
        if inline?.contains(.emphasized) == true { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }

        var attributes: [NSAttributedString.Key: Any] = [.font: font,
                                                         .foregroundColor: NSColor.textColor,
                                                         .paragraphStyle: paragraph]
        if inline?.contains(.strikethrough) == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if inline?.contains(.code) == true { attributes[.backgroundColor] = NSColor.quaternaryLabelColor.withAlphaComponent(0.08) }
        return attributes
    }
}

private final class FormulaAttachment: NSTextAttachment {
    var verticalOffset: CGFloat = 0

    override func attachmentBounds(
        for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect,
        glyphPosition position: CGPoint, characterIndex charIndex: Int
    ) -> CGRect {
        guard let image, image.size.width > 0 else { return .zero }
        let scale = min(1, max(1, lineFrag.width) / image.size.width)
        return CGRect(x: 0, y: verticalOffset * scale, width: image.size.width * scale, height: image.size.height * scale)
    }
}
