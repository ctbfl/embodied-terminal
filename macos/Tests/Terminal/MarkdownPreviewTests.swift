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
        let text = try #require(textView.textStorage)
        #expect(text.string == "Results\nObservation\n\u{FFFC}\n•  Next run")
        let position = (text.string as NSString).range(of: "\u{FFFC}").location
        let attachment = try #require(text.attribute(.attachment, at: position, effectiveRange: nil) as? NSTextAttachment)
        #expect(attachment.image != nil)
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
