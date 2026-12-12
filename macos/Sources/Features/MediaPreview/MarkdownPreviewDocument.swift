import Foundation

struct MarkdownPreviewDocument: Sendable {
    enum Origin: Sendable {
        case local(URL)
        case remote(SSHFileTransfer.Source, String)
    }

    let origin: Origin?
    struct Formula: Sendable {
        let latex: String
        let source: String
        let inline: Bool
    }

    enum Segment {
        case text(Substring)
        case formula(Formula)
    }

    let text: AttributedString
    let videos: [URL: MarkdownVideoReference]
    private let tokens: FormulaTokens
    var formulas: [String: Formula] { tokens.formulas }

    init(source: String, origin: Origin? = nil) throws {
        self.origin = origin
        var tokens = FormulaTokens()
        let withDisplay = try Self.extractDisplayFormulas(from: source, tokens: &tokens)
        let formulas = try Self.extractInlineFormulas(from: withDisplay, tokens: &tokens)
        var videos: [URL: MarkdownVideoReference] = [:]
        let markdown = try MarkdownVideoReference.normalize(formulas, into: &videos)
        self.videos = videos
        try Task.checkCancellation()
        let positioned = (markdown.utf8.contains(UInt8(ascii: "!")) && markdown.contains("![")) ||
            (markdown.utf8.contains(UInt8(ascii: "<")) && markdown.contains("<img"))
        text = try AttributedString(markdown: markdown, options: .init(
            interpretedSyntax: .full, appliesSourcePositionAttributes: positioned))
        self.tokens = tokens
    }

    /// An inline formula can share a Markdown run with the text on either side.
    func segments(for run: String) -> [Segment] {
        guard !formulas.isEmpty else { return [.text(run[...])] }
        var segments: [Segment] = []
        var cursor = run.startIndex
        var search = run.startIndex
        while let prefix = run.range(of: tokens.prefix, range: search..<run.endIndex) {
            let digits = run[prefix.upperBound...].prefix(while: \.isNumber)
            guard run[digits.endIndex...].first == "@" else {
                search = prefix.upperBound
                continue
            }
            search = run.index(after: digits.endIndex)
            guard let formula = formulas[String(run[prefix.lowerBound..<search])] else { continue }
            if cursor < prefix.lowerBound { segments.append(.text(run[cursor..<prefix.lowerBound])) }
            segments.append(.formula(formula))
            cursor = search
        }
        if cursor < run.endIndex { segments.append(.text(run[cursor...])) }
        return segments
    }

    private struct FormulaTokens: Sendable {
        let prefix = "@EmbodiedMath" + UUID().uuidString.replacingOccurrences(of: "-", with: "") + "@"
        var formulas: [String: Formula] = [:]

        mutating func insert(latex: String, source: String, inline: Bool) -> String {
            let key = prefix + String(formulas.count) + "@"
            formulas[key] = Formula(latex: latex, source: source, inline: inline)
            return key
        }
    }

    private struct Fence {
        let marker: Character
        let length: Int
        let hasInfo: Bool

        init?(_ line: Substring) {
            let indent = line.prefix(while: { $0 == " " }).count
            let content = line.dropFirst(indent)
            guard indent <= 3, let marker = content.first, marker == "~" || marker == "\u{60}" else { return nil }
            let length = content.prefix(while: { $0 == marker }).count
            guard length >= 3 else { return nil }
            self.marker = marker
            self.length = length
            self.hasInfo = !content.dropFirst(length).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        func closes(_ opening: Fence) -> Bool {
            marker == opening.marker && length >= opening.length && !hasInfo
        }
    }

    private static func extractDisplayFormulas(from source: String, tokens: inout FormulaTokens) throws -> String {
        guard (source.contains("\\[") && source.contains("\\]")) || source.contains("$$") else { return source }
        // A backtick code span can contain line breaks and look like a display formula.
        let inlineCode = try inlineCodeRanges(in: source)
        var codeIndex = inlineCode.startIndex
        var markdown = ""
        var pending = ""
        var openFence: Fence?
        var openFormula: MathPreview.DisplayDelimiter?

        func flushPending(complete: Bool = false) {
            if complete, let latex = MathPreview.displayBody(from: pending) {
                let source = pending.trimmingCharacters(in: .whitespacesAndNewlines)
                markdown += "\n" + tokens.insert(latex: latex, source: source, inline: false) + "\n\n"
            } else {
                markdown += pending
            }
            pending = ""
            openFormula = nil
        }

        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let content = line.drop(while: { $0 == " " })
            while codeIndex < inlineCode.endIndex && inlineCode[codeIndex].upperBound <= content.startIndex {
                codeIndex += 1
            }
            if codeIndex < inlineCode.endIndex, inlineCode[codeIndex].contains(content.startIndex) {
                flushPending()
                markdown += line + "\n"
                continue
            }
            let opening = line.prefix(while: { $0 == " " }).count <= 3 ? MathPreview.DisplayDelimiter(opening: content) : nil
            let fence = Fence(line)

            if let opening = openFence {
                if let fence, fence.closes(opening) { openFence = nil }
                markdown += line + "\n"
                continue
            }
            if let fence {
                flushPending()
                openFence = fence
                markdown += line + "\n"
                continue
            }

            if let open = openFormula {
                let dollarClosingLine = open == .dollars && trimmed == open.closing
                let opensAnother = opening != nil && !dollarClosingLine
                if !opensAnother && !(open == .dollars && trimmed.isEmpty) {
                    pending += line + "\n"
                    if trimmed.hasSuffix(open.closing) { flushPending(complete: true) }
                    continue
                }
                flushPending()
            }

            guard let opening else {
                markdown += line + "\n"
                continue
            }
            pending = line + "\n"
            openFormula = opening
            if trimmed != opening.opening, trimmed.hasSuffix(opening.closing) {
                flushPending(complete: true)
            }
        }
        return markdown + pending
    }

    private static func inlineCodeRanges(in source: String) throws -> [Range<String.Index>] {
        guard source.contains("\u{60}") else { return [] }
        return try positionedMarkdown(source).runs.compactMap { run in
            guard run.inlinePresentationIntent?.contains(.code) == true, let position = run.markdownSourcePosition else { return nil }
            return Range(position, in: source)
        }.sorted { $0.lowerBound < $1.lowerBound }
    }

    private static func positionedMarkdown(_ source: String) throws -> AttributedString {
        try AttributedString(markdown: source, options: .init(interpretedSyntax: .full, appliesSourcePositionAttributes: true))
    }

    private static func extractInlineFormulas(from source: String, tokens: inout FormulaTokens) throws -> String {
        guard source.contains("$") else { return source }
        // Use Foundation to identify code and link boundaries. Read math from the source
        // so Markdown formatting and escaping do not change the LaTeX before rendering.
        let parsed = try positionedMarkdown(source)
        var markdown = ""
        var cursor = source.startIndex
        var span: Range<String.Index>?
        var block: Int?

        func flushSpan() {
            guard let current = span else { return }
            for range in MathPreview.inlineRanges(in: source[current]) where range.lowerBound >= cursor {
                markdown += source[cursor..<range.lowerBound]
                let formula = source[range]
                markdown += tokens.insert(latex: String(formula.dropFirst().dropLast()), source: String(formula), inline: true)
                cursor = range.upperBound
            }
            span = nil
        }

        for run in parsed.runs {
            let component = run.presentationIntent?.components.first
            if case .codeBlock = component?.kind {
                flushSpan()
                continue
            }
            guard run.inlinePresentationIntent?.contains(.code) != true, run.link == nil, run.imageURL == nil,
                  let position = run.markdownSourcePosition, let range = Range(position, in: source) else {
                flushSpan()
                continue
            }
            if let current = span, block == component?.identity, current.upperBound <= range.lowerBound,
               source[current.upperBound..<range.lowerBound].allSatisfy({ $0.isWhitespace || "*_~".contains($0) }) {
                span = current.lowerBound..<range.upperBound
            } else {
                flushSpan()
                span = range
            }
            block = component?.identity
        }
        flushSpan()
        return markdown + source[cursor...]
    }
}
