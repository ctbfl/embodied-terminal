import Foundation

struct MarkdownPreviewDocument: Sendable {
    let text: AttributedString
    let formulas: [String: String]

    init(source: String) throws {
        let prepared = Self.extractDisplayFormulas(from: source)
        text = try AttributedString(markdown: prepared.markdown, options: .init(interpretedSyntax: .full))
        formulas = prepared.formulas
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

    private static func extractDisplayFormulas(from source: String) -> (markdown: String, formulas: [String: String]) {
        guard source.contains("\\["), source.contains("\\]") else { return (source, [:]) }
        let marker = "EmbodiedMath" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        var formulas: [String: String] = [:]
        var markdown = ""
        var pending = ""
        var openFence: Fence?

        let lines = source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let opensFormula = line.prefix(while: { $0 == " " }).count <= 3 &&
                line.drop(while: { $0 == " " }).hasPrefix("\\[")
            let fence = Fence(line)

            if openFence != nil || fence != nil || opensFormula {
                // An unfinished formula should stay in the Markdown as source.
                markdown += pending
                pending = ""
            }
            if let opening = openFence {
                if let fence, fence.closes(opening) { openFence = nil }
                markdown += line + "\n"
                continue
            }
            if let fence {
                openFence = fence
                markdown += line + "\n"
                continue
            }
            guard opensFormula || !pending.isEmpty else {
                markdown += line + "\n"
                continue
            }

            pending += line + "\n"
            if trimmed.hasSuffix("\\]") {
                if let body = MathPreview.displayBody(from: pending) {
                    let key = marker + String(formulas.count)
                    formulas[key] = body
                    markdown += "\n" + key + "\n\n"
                } else {
                    markdown += pending
                }
                pending = ""
            }
        }

        return (markdown + pending, formulas)
    }
}
