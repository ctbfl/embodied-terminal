import AppKit
import SwiftMath

enum MathPreview {
    enum DisplayDelimiter {
        case brackets, dollars

        var opening: String { self == .brackets ? "\\[" : "$$" }
        var closing: String { self == .brackets ? "\\]" : "$$" }

        init?<S: StringProtocol>(opening text: S) {
            if text.hasPrefix("\\[") {
                self = .brackets
            } else if text.hasPrefix("$$"), !text.hasPrefix("$$$") {
                self = .dollars
            } else {
                return nil
            }
        }
    }

    /// Recognize a complete display formula without interpreting Markdown escapes.
    static func displayBody(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let delimiter = DisplayDelimiter(opening: trimmed), trimmed.hasSuffix(delimiter.closing) else { return nil }
        let body = trimmed.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        switch delimiter {
        case .brackets:
            guard !body.contains("\\["), !body.contains("\\]") else { return nil }
        case .dollars:
            let closing = trimmed.index(trimmed.endIndex, offsetBy: -2)
            guard !isEscaped(closing, in: trimmed[...]),
                  !body.indices.contains(where: { body[$0] == "$" && !isEscaped($0, in: body[...]) }) else { return nil }
        }
        return body
    }

    static func clipboardBody(from text: String) -> String? {
        // Most clipboard changes are unrelated to math. Avoid trimming a large
        // source file or log twice on the main thread before rejecting it.
        guard let first = text.first(where: { !$0.isWhitespace }), first == "$" || first == "\\" else { return nil }
        if let body = displayBody(from: text) { return body }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("$"), let range = inlineRanges(in: trimmed[...]).first,
              range == trimmed.startIndex..<trimmed.endIndex else { return nil }
        return String(trimmed.dropFirst().dropLast())
    }

    /// Match single-dollar spans within one line using the Pandoc boundary rules.
    static func inlineRanges(in text: Substring) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var opening: String.Index?
        for index in text.indices {
            if text[index].isNewline { opening = nil }
            guard text[index] == "$", !isEscaped(index, in: text) else { continue }
            let next = text.index(after: index)
            let previous = index == text.startIndex ? nil : text[text.index(before: index)]
            let following = next == text.endIndex ? nil : text[next]
            guard previous != "$", following != "$" else {
                opening = nil
                continue
            }
            if let start = opening, previous?.isWhitespace == false, following?.isNumber != true {
                ranges.append(start..<next)
                opening = nil
            } else {
                opening = following?.isWhitespace == false ? index : nil
            }
        }
        return ranges
    }

    private static func isEscaped(_ index: String.Index, in text: Substring) -> Bool {
        var cursor = index
        var escaped = false
        while cursor > text.startIndex {
            cursor = text.index(before: cursor)
            guard text[cursor] == "\\" else { break }
            escaped.toggle()
        }
        return escaped
    }

    @MainActor
    static func image(for latex: String, fontSize: CGFloat) throws -> NSImage {
        try renderAdaptive(latex, fontSize: fontSize, inline: false).image
    }

    @MainActor
    static func renderAdaptive(
        _ latex: String, fontSize: CGFloat, inline: Bool
    ) throws -> (image: NSImage, descent: CGFloat) {
        // SwiftMath resolves the glyph color when it creates the image.
        let mode: MTMathUILabelMode = inline ? .text : .display
        let light = try render(latex, fontSize: fontSize, mode: mode, appearance: .aqua)
        let dark = try render(latex, fontSize: fontSize, mode: mode, appearance: .darkAqua)
        let adaptive = NSImage(size: light.image.size, flipped: false) { bounds in
            let appearance = NSAppearance.currentDrawing()
            let image = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark.image : light.image
            image.draw(in: bounds)
            return true
        }
        adaptive.cacheMode = .never
        return (adaptive, light.descent)
    }

    @MainActor
    private static func render(
        _ latex: String, fontSize: CGFloat, mode: MTMathUILabelMode, appearance: NSAppearance.Name
    ) throws -> (image: NSImage, descent: CGFloat) {
        guard let appearance = NSAppearance(named: appearance) else { throw CocoaError(.fileReadCorruptFile) }
        var textColor = NSColor.textColor
        appearance.performAsCurrentDrawingAppearance {
            textColor = NSColor(cgColor: NSColor.textColor.cgColor) ?? .textColor
        }
        var formula = MathImage(latex: latex, fontSize: fontSize, textColor: textColor, labelMode: mode)
        let (error, image, layout) = formula.asImage()
        if let error { throw error }
        guard let image, let layout, image.size.width > 0, image.size.height > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (image, layout.descent)
    }
}
