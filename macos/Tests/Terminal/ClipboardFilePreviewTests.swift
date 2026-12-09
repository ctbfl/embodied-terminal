import AppKit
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

    @Test(arguments: ["", "hello", "notes/", "one.png\ntwo.png", "https://example.org/foo.md", "file:///tmp/plot.png", "file.zip"])
    func skipsClipboardTextThatIsNotAPreviewablePath(_ selection: String) {
        #expect(MediaFilePreview.clipboardFilePath(from: selection) == nil)
    }

    @Test func resolvesLocalFileNamesAndRelativePathsFromTheCurrentDirectory() {
        let cwd = "/tmp/terminal results/current"
        #expect(MediaFilePreview.localURL(from: "plot [1].png", workingDirectory: cwd)?.path == cwd + "/plot [1].png")
        #expect(MediaFilePreview.localURL(from: "notes/report.md", workingDirectory: cwd)?.path == cwd + "/notes/report.md")
        #expect(MediaFilePreview.localURL(from: "../script.py", workingDirectory: cwd)?.standardizedFileURL.path
                == "/tmp/terminal results/script.py")
        #expect(MediaFilePreview.localURL(from: "plot.png", workingDirectory: nil) == nil)
        #expect(MediaFilePreview.localURL(from: "https://example.org/plot.png", workingDirectory: cwd) == nil)
        #expect(MediaFilePreview.localURL(from: "file:plot.png", workingDirectory: cwd) == nil)
    }

    @MainActor @Test(arguments: [false, true])
    func missingCopiedFileLeavesThePreviewClosed(absolute: Bool) throws {
        let cwd = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let copiedPath = absolute ? cwd.appendingPathComponent("missing.png").path : "missing.png"
        let file = try #require(MediaFilePreview.localURL(from: copiedPath, workingDirectory: cwd.path))
        let preview = MediaFilePreview()
        defer { preview.dismiss() }

        #expect(!preview.showLocal(file, relativeTo: nil, failureMode: .silent))
        #expect(!NSApp.windows.contains { $0.delegate === preview })
    }
}
