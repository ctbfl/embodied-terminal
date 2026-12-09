import AppKit
import Testing
@testable import Ghostty

@Suite
struct MarkdownPreviewTests {
    private static let boxedFormula = #"""
    \[
    \boxed{\zeta(s)=0,\quad 0<\operatorname{Re}(s)<1
    \quad\Longrightarrow\quad \operatorname{Re}(s)=\frac12.}
    \]
    """#

    @MainActor @Test func rendersAStandaloneBoxedFormula() throws {
        let latex = try #require(MathPreview.displayBody(from: " \n" + Self.boxedFormula + "\n"))
        #expect(latex.hasPrefix(#"\boxed{"#))
        #expect(latex.contains(#"\operatorname{Re}"#))
        let image = try MathPreview.image(for: latex, fontSize: 28)
        #expect(image.size.width > 100)
        #expect(image.size.height > 10)
    }

    @MainActor @Test func formulaInkAdaptsWhenTheSameImageIsReused() throws {
        let image = try MathPreview.image(for: "x^2", fontSize: 28)
        let light = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))
        #expect(try Self.formulaInk(in: image, under: light) < 0.15)
        #expect(try Self.formulaInk(in: image, under: dark) > 0.85)
        #expect(try Self.formulaInk(in: image, under: light) < 0.15)
    }

    @Test(arguments: [#"\[ \]"#, #"\[ x"#, #"\[x\] and \[y\]"#, #"Text \[x\]"#])
    func ignoresIncompleteOrMixedClipboardText(_ text: String) {
        #expect(MathPreview.displayBody(from: text) == nil)
    }

    @MainActor @Test func displaysMarkdownAndItsFormulaInTheSameTextView() throws {
        let source = "# Results\n\n**Observation**\n\n" + Self.boxedFormula + "\n\n- Next run"
        let document = try MarkdownPreviewDocument(source: source.replacingOccurrences(of: "\n", with: "\r\n"))
        #expect(document.formulas.count == 1)
        let view = MarkdownPreviewView.make(document: document)
        let textView = try #require(view.documentView as? NSTextView)
        #expect(view.drawsBackground && textView.drawsBackground)
        #expect(view.backgroundColor == .textBackgroundColor && textView.backgroundColor == .textBackgroundColor)
        let text = try #require(textView.textStorage)
        #expect(text.string == "Results\nObservation\n\u{FFFC}\n•  Next run")
        let position = (text.string as NSString).range(of: "\u{FFFC}").location
        let attachment = try #require(text.attribute(.attachment, at: position, effectiveRange: nil) as? NSTextAttachment)
        let image = try #require(attachment.image)
        let dark = try #require(NSAppearance(named: .darkAqua))
        #expect(try Self.formulaInk(in: image, under: dark) > 0.85)
    }

    @MainActor private static func formulaInk(in image: NSImage, under appearance: NSAppearance) throws -> CGFloat {
        let width = Int(ceil(image.size.width))
        let height = Int(ceil(image.size.height))
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                 bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                 colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        appearance.performAsCurrentDrawingAppearance {
            image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        }
        for y in 0..<height {
            for x in 0..<width {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), pixel.alphaComponent > 0.95 else { continue }
                return pixel.redComponent
            }
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    @Test func preservesCodeAndExtractsOnlyDisplayMath() throws {
        let fence = String(repeating: "\u{60}", count: 3)
        let source = "\(fence)latex\n\\[literal\\]\n\(fence)\n\n~~~\n\\[also literal\\]\n~~~\n\n" +
            "    \\[indented\\]\n\n\\[x^2\\]\n\n\\[unfinished"
        let document = try MarkdownPreviewDocument(source: source)
        #expect(Set(document.formulas.values) == ["x^2"])
        let text = String(document.text.characters)
        #expect(text.contains(#"\[literal\]"#))
        #expect(text.contains(#"\[also literal\]"#))
        #expect(text.contains(#"\[indented\]"#))
        #expect(text.contains("unfinished"))
    }

    @Test func acceptsMarkdownPathsForLocalAndSSHPreview() {
        #expect(MediaFilePreview.mediaPath(from: "/tmp/Experiment Log.md") == "/tmp/Experiment Log.md")
        #expect(MediaFilePreview.localURL(from: "./results.MARKDOWN", workingDirectory: "/tmp")?.lastPathComponent == "results.MARKDOWN")
    }
}
