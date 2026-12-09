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

    @Test(arguments: [
        ("$$x^2$$", "x^2"),
        ("$$\n\\frac{x}{2}\n$$", #"\frac{x}{2}"#),
        (#"$\sqrt{\$4}$"#, #"\sqrt{\$4}"#),
        (#"\[x+1\]"#, "x+1"),
    ])
    func acceptsCompleteClipboardFormulas(_ text: String, body: String) {
        #expect(MathPreview.clipboardBody(from: text) == body)
    }

    @Test(arguments: ["$19.99", "$20 and $30", "$ x$", "$x $", "$a$ and $b$", "$$x$$ trailing", "$$x", "$$$x$$$", #"$$x\$$"#])
    func leavesCurrencyAndMixedClipboardContentAlone(_ text: String) {
        #expect(MathPreview.clipboardBody(from: text) == nil)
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
        #expect(Set(document.formulas.values.map(\.latex)) == ["x^2"])
        let text = String(document.text.characters)
        #expect(text.contains(#"\[literal\]"#))
        #expect(text.contains(#"\[also literal\]"#))
        #expect(text.contains(#"\[indented\]"#))
        #expect(text.contains("unfinished"))
    }

    @Test func recognizesOneLineAndMultilineDollarBlocks() throws {
        let source = "Before.\r\n$$x^2$$\r\n\r\n$$\r\n\\frac{x}{2}\r\n$$\r\n\r\nAfter."
        let document = try MarkdownPreviewDocument(source: source)
        #expect(Set(document.formulas.values.map(\.latex)) == ["x^2", #"\frac{x}{2}"#])
        #expect(document.formulas.values.allSatisfy { !$0.inline })
        let bad = try MarkdownPreviewDocument(source: "$$unfinished\n\n$$valid$$\n\n$$\n\ntext\n$$")
        #expect(bad.formulas.values.map(\.latex) == ["valid"])
        #expect(String(bad.text.characters).contains("$$unfinished"))
    }

    @MainActor @Test func keepsInlineFormulasOnTheSameLineAsText() throws {
        let source = #"🧪 **Energy $E=mc^2$ and $\sqrt{3}$** were reported."#
        let document = try MarkdownPreviewDocument(source: source)
        #expect(Set(document.formulas.values.map(\.latex)) == ["E=mc^2", #"\sqrt{3}"#])
        #expect(document.formulas.values.allSatisfy { $0.inline })
        let text = MarkdownPreviewView.attributedText(for: document)
        #expect(text.string == "🧪 Energy \u{FFFC} and \u{FFFC} were reported.")
        let firstFormula = (text.string as NSString).range(of: "\u{FFFC}").location
        let attachment = try #require(text.attribute(.attachment, at: firstFormula, effectiveRange: nil) as? NSTextAttachment)
        #expect(attachment.image != nil)
        let paragraph = try #require(text.attribute(.paragraphStyle, at: firstFormula, effectiveRange: nil) as? NSParagraphStyle)
        #expect(paragraph.alignment != .center)
    }

    @Test func preservesRawTexAcrossMarkdownRunsAndTableCells() throws {
        let source = #"""
        Before $a_i+\{x\}+*z*$ and $\text{\$5}$ after.

        | Variable | Value |
        | --- | --- |
        | Test | $b_i$ |
        """#
        let document = try MarkdownPreviewDocument(source: source)
        #expect(Set(document.formulas.values.map(\.latex)) == [#"a_i+\{x\}+*z*"#, #"\text{\$5}"#, "b_i"])
    }

    @MainActor @Test func tableKeepsEmptyCellsAndUsesTheDeclaredAlignment() throws {
        let source = """
        Before

        | Name | Window | Score |
        | :--- | :---: | ---: |
        | **First** test | | $x^2$ |
        ||||
        | Second | center | 7 |

        After
        """
        let document = try MarkdownPreviewDocument(source: source)
        let text = MarkdownPreviewView.attributedText(for: document)
        var cells: [(NSTextTableBlock, NSParagraphStyle, String)] = []
        text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let paragraph = value as? NSParagraphStyle, let block = paragraph.textBlocks.first as? NSTextTableBlock else { return }
            cells.append((block, paragraph, (text.string as NSString).substring(with: range)))
        }
        #expect(cells.count == 12)
        #expect(cells.first?.0.table.numberOfColumns == 3)
        #expect(cells.first { $0.0.startingRow == 1 && $0.0.startingColumn == 1 }?.2 == "\n")
        #expect(cells.first { $0.0.startingRow == 3 && $0.0.startingColumn == 1 }?.1.alignment == .center)
        #expect(cells.last?.1.alignment == .right)
        #expect(text.string.hasSuffix("\nAfter"))
    }

    @MainActor @Test func fencedCodeKeepsIndentationAndBlankLinesInItsOwnBlock() throws {
        let code = "def f(x):\n    # Keep this blank line\n\n    return x + 1\n"
        let source = "Before\n\n~~~python\n\(code)~~~\n\nAfter"
        let document = try MarkdownPreviewDocument(source: source)
        let text = MarkdownPreviewView.attributedText(for: document)
        #expect(text.string == "Before\n\(code)After")
        let position = (text.string as NSString).range(of: "def").location
        let paragraph = try #require(text.attribute(.paragraphStyle, at: position, effectiveRange: nil) as? NSParagraphStyle)
        #expect(paragraph.textBlocks.first?.backgroundColor != nil)

        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 380, height: 600))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let glyphs = layout.glyphRange(forCharacterRange: NSRange(location: position, length: 3), actualCharacterRange: nil)
        let first = layout.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
        let last = layout.lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
        #expect(first.minY == last.minY)
    }

    @MainActor @Test func largeTablesKeepTheirTextWithoutBuildingThousandsOfNativeCells() throws {
        let columns = 16
        let headers = "| " + (0..<columns).map { "Field \($0)" }.joined(separator: " | ") + " |"
        let separator = String(repeating: "| --- ", count: columns) + "|"
        let row = String(repeating: "| value ", count: columns) + "|"
        let source = headers + "\n" + separator + "\n" + String(repeating: row + "\n", count: 260)
        let document = try MarkdownPreviewDocument(source: source)
        let text = MarkdownPreviewView.attributedText(for: document)
        #expect(text.string.contains("Field 0\tField 1"))
        let paragraph = try #require(text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        #expect(paragraph.textBlocks.isEmpty)
    }

    @MainActor @Test func syntaxHighlightUsesExplicitLanguagesAndAdaptsColors() async throws {
        let source = "def f(x):\n    return \"hello\"\n"
        let tints = await CodeSyntaxHighlighter.tints(for: source, language: "python")
        let light = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))
        let keyword = (source as NSString).range(of: "return").location
        let token = try #require(tints.first { NSLocationInRange(keyword, $0.range) })
        var day: NSColor?
        var night: NSColor?
        light.performAsCurrentDrawingAppearance { day = token.color.usingColorSpace(.sRGB) }
        dark.performAsCurrentDrawingAppearance { night = token.color.usingColorSpace(.sRGB) }
        #expect(day != nil && night != nil && day != night)
        #expect(tints.count > 1)

        let unknown = await CodeSyntaxHighlighter.tints(for: source, language: "unrecognized-language")
        #expect(unknown.isEmpty)
    }

    @MainActor @Test func leavesCurrencyEscapedDollarsCodeAndLinkDestinationsAsText() throws {
        let source = #"""
        Prices $20 and $30. Escaped \$literal\$. Code `$inline_code$`. Math $x^2$.
        A [link](https://example.org/$path$/) and <https://example.org/$autolink$/>.

            $indented$

        > ```bash
        > $quoted_code$
        > ```

        ~~~
        $$fenced$$
        ~~~

        A code span ``starts
        $$multiline_code$$
        and ends``.
        """#
        let document = try MarkdownPreviewDocument(source: source)
        #expect(document.formulas.values.map(\.latex) == ["x^2"])
        let text = MarkdownPreviewView.attributedText(for: document)
        #expect(text.string.contains("Prices $20 and $30. Escaped $literal$. Code $inline_code$."))
        #expect(text.string.contains("$indented$"))
        #expect(text.string.contains("$quoted_code$"))
        #expect(text.string.contains("$$fenced$$"))
        #expect(text.string.contains("$$multiline_code$$"))
        let link = (text.string as NSString).range(of: "link").location
        #expect(text.attribute(.link, at: link, effectiveRange: nil) as? URL == URL(string: "https://example.org/$path$/"))
    }

    @MainActor @Test func showsTheOriginalSourceForUnsupportedMath() throws {
        let source = #"Before $\notacommand{x}$ after."#
        let document = try MarkdownPreviewDocument(source: source)
        #expect(document.formulas.count == 1)
        #expect(MarkdownPreviewView.attributedText(for: document).string == source)
    }

    @Test func acceptsMarkdownPathsForLocalAndSSHPreview() {
        #expect(MediaFilePreview.clipboardFilePath(from: "/tmp/Experiment Log.md")?.path == "/tmp/Experiment Log.md")
        #expect(MediaFilePreview.localURL(from: "./results.MARKDOWN", workingDirectory: "/tmp")?.lastPathComponent == "results.MARKDOWN")
    }
}
