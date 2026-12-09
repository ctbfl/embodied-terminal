import AppKit

@MainActor
enum MarkdownPreviewView {
    static func make(document: MarkdownPreviewDocument) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        scroll.autohidesScrollers = true
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.isEditable = false
        textView.isSelectable = true
        textView.textContainerInset = CGSize(width: 14, height: 10)
        textView.textStorage?.setAttributedString(attributedText(for: document))
        return scroll
    }

    static func attributedText(for document: MarkdownPreviewDocument) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var previousBlock: Int?
        var previousListItem: Int?
        var endsWithNewline = false
        var images: [String: NSImage] = [:]

        for run in document.text.runs {
            let text = String(document.text[run.range].characters)
            let components = run.presentationIntent?.components ?? []
            let block = components.first
            let blockChanged = block?.identity != previousBlock
            if result.length > 0, blockChanged {
                if case let .tableCell(column) = block?.kind, column > 0 {
                    result.append(NSAttributedString(string: "\t"))
                } else if !endsWithNewline {
                    result.append(NSAttributedString(string: "\n"))
                }
            }
            previousBlock = block?.identity

            if let latex = document.formulas[text] {
                if let image = images[latex] ?? (try? MathPreview.image(for: latex, fontSize: 17)) {
                    images[latex] = image
                    let attachment = FormulaAttachment(data: nil, ofType: nil)
                    attachment.image = image
                    let formula = NSMutableAttributedString(attachment: attachment)
                    let paragraph = NSMutableParagraphStyle()
                    paragraph.alignment = .center
                    paragraph.paragraphSpacing = 6
                    formula.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: formula.length))
                    result.append(formula)
                } else {
                    result.append(NSAttributedString(string: "\\[\n" + latex + "\n\\]",
                        attributes: [.font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular),
                                     .foregroundColor: NSColor.textColor]))
                }
                endsWithNewline = false
                continue
            }

            let attributes = style(for: block?.kind, components: components, inline: run.inlinePresentationIntent, link: run.link)
            if blockChanged, let label = listLabel(for: components, previous: &previousListItem) {
                result.append(NSAttributedString(string: label, attributes: attributes))
            }
            result.append(NSAttributedString(string: text, attributes: attributes))
            endsWithNewline = text.hasSuffix("\n")
        }
        return result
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
        inline: InlinePresentationIntent?, link: URL?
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
            paragraph.headIndent = 8
            paragraph.firstLineHeadIndent = 8
        case .tableCell:
            font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            paragraph.defaultTabInterval = 125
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
                font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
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
        if let link, let scheme = link.scheme?.lowercased(), ["https", "http", "mailto"].contains(scheme) {
            attributes[.link] = link
        }
        return attributes
    }
}

private final class FormulaAttachment: NSTextAttachment {
    override func attachmentBounds(
        for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect,
        glyphPosition position: CGPoint, characterIndex charIndex: Int
    ) -> CGRect {
        guard let image, image.size.width > 0 else { return .zero }
        let scale = min(1, max(1, lineFrag.width) / image.size.width)
        return CGRect(origin: .zero, size: CGSize(width: image.size.width * scale, height: image.size.height * scale))
    }
}
