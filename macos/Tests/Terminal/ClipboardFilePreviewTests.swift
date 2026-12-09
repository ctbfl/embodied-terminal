import Testing
@testable import Ghostty

@Suite
struct ClipboardFilePreviewTests {
    @Test(arguments: [
        ("plot.png", "plot.png"),
        ("./plot [1].png", "./plot [1].png"),
        ("'../results/café 1.md'", "../results/café 1.md"),
        ("~/results/plot.png", "~/results/plot.png"),
        ("/work/results/plot.png", "/work/results/plot.png"),
    ])
    func recognizesLiteralClipboardPaths(_ selection: String, expected: String) {
        #expect(MediaFilePreview.clipboardFilePath(from: selection)?.path == expected)
    }

    @Test(arguments: ["notes/main.swift", "/work/main.swift", "lib/main.zig", "Makefile", "app.ts"])
    func recognizesSourceCodePaths(_ path: String) {
        #expect(MediaFilePreview.clipboardFilePath(from: path)?.renderer == .text)
    }

    @Test(arguments: ["", "hello", "notes/", "one.png\ntwo.png", "https://example.org/foo.md", "file:///tmp/plot.png", "file.zip"])
    func skipsClipboardTextThatIsNotAPreviewablePath(_ selection: String) {
        #expect(MediaFilePreview.clipboardFilePath(from: selection) == nil)
    }
}
