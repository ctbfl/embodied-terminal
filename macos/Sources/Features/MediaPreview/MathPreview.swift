import AppKit
import SwiftMath

enum MathPreview {
    /// Recognize a complete display formula without interpreting Markdown escapes.
    static func displayBody(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("\\["), trimmed.hasSuffix("\\]") else { return nil }
        let body = trimmed.dropFirst(2).dropLast(2).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, !body.contains("\\["), !body.contains("\\]") else { return nil }
        return body
    }

    @MainActor
    static func image(for latex: String, fontSize: CGFloat) throws -> NSImage {
        let formula = MTMathImage(latex: latex, fontSize: fontSize, textColor: .labelColor)
        let (error, image) = formula.asImage()
        if let error { throw error }
        guard let image, image.size.width > 0, image.size.height > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }
}
