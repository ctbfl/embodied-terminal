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
        // SwiftMath resolves the glyph color when it creates the image.
        let light = try render(latex, fontSize: fontSize, appearance: .aqua)
        let dark = try render(latex, fontSize: fontSize, appearance: .darkAqua)
        let adaptive = NSImage(size: light.size, flipped: false) { bounds in
            let appearance = NSAppearance.currentDrawing()
            let image = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            image.draw(in: bounds)
            return true
        }
        adaptive.cacheMode = .never
        return adaptive
    }

    @MainActor
    private static func render(_ latex: String, fontSize: CGFloat, appearance: NSAppearance.Name) throws -> NSImage {
        guard let appearance = NSAppearance(named: appearance) else { throw CocoaError(.fileReadCorruptFile) }
        var textColor = NSColor.textColor
        appearance.performAsCurrentDrawingAppearance {
            textColor = NSColor(cgColor: NSColor.textColor.cgColor) ?? .textColor
        }
        let formula = MTMathImage(latex: latex, fontSize: fontSize, textColor: textColor)
        let (error, image) = formula.asImage()
        if let error { throw error }
        guard let image, image.size.width > 0, image.size.height > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return image
    }
}
