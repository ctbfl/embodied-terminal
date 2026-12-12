import AppKit
import Testing
@testable import Ghostty

@Suite
struct ClipboardFilePreviewTests {
    @Test func largeClipboardTextIsRejectedBeforeURLAndPathParsing() {
        let code = String(repeating: "print('sample')\n", count: 65536)
        #expect(MathPreview.clipboardBody(from: code) == nil)
        #expect(MediaFilePreview.explicitLocalURL(from: code) == nil)
        #expect(MediaFilePreview.clipboardFilePath(from: code) == nil)
        #expect(MathPreview.clipboardBody(from: "  \n\\[x+1\\]") == "x+1")
        #expect(MediaFilePreview.explicitLocalURL(from: "  'file:///work/result.png' ")?.path == "/work/result.png")
    }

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

    @Test(arguments: [
        ("notes/main.swift", FilePreviewRenderer.code),
        ("/work/main.swift", .code),
        ("lib/main.zig", .text),
        ("Makefile", .text),
        ("app.ts", .code),
    ])
    func recognizesSourceCodePaths(_ path: String, renderer: FilePreviewRenderer) {
        #expect(MediaFilePreview.clipboardFilePath(from: path)?.renderer == renderer)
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

    @Test func codeLineNumbersUseSourceOffsets() {
        let source = "😀\r\n\ncontinue\r"
        #expect(CodePreviewLineNumbers.lineStarts(in: source) == [0, 4, 5, 14])
        #expect(CodePreviewLineNumbers.lineStarts(in: "") == [0])
        #expect(CodePreviewLineNumbers.lineStarts(in: "end") == [0])
    }

    @MainActor @Test func expandingALocalCodePreviewKeepsTheCodeVisibleBesideTheLineNumbers() async throws {
        func findCodeView(in view: NSView) -> CodePreviewView? {
            (view as? CodePreviewView) ?? view.subviews.lazy.compactMap { findCodeView(in: $0) }.first
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("example.py")
        let source = "print('Hello')\nprint('World')\n"
        try source.write(to: file, atomically: false, encoding: .utf8)

        let preview = MediaFilePreview()
        defer { preview.dismiss() }
        let shell = Process()
        let input = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/zsh")
        shell.arguments = ["-fc", "read -r input"]
        shell.currentDirectoryURL = directory
        shell.standardInput = input
        try shell.run()
        defer {
            input.fileHandleForWriting.closeFile()
            shell.waitUntilExit()
        }
        let cwd = try #require(MediaPreviewCoordinator.localShellDirectory(foregroundPID: Int(shell.processIdentifier)))
        #expect(MediaPreviewCoordinator.localShellDirectory(foregroundPID: Int(getpid())) == nil)

        let path = try #require(MediaFilePreview.localURL(from: "example.py", workingDirectory: cwd))
        #expect(path.resolvingSymlinksInPath() == file.resolvingSymlinksInPath())
        #expect(preview.showLocal(path, relativeTo: nil, failureMode: .silent))
        let panel = try #require(NSApp.windows.first { $0.delegate === preview } as? MediaPreviewPanel)
        let content = try #require(panel.contentView)
        let timeout = ContinuousClock.now + .seconds(2)
        while findCodeView(in: content) == nil, ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(10))
        }

        let code = try #require(findCodeView(in: content))
        let gutter = try #require(code.subviews.first { $0 is CodePreviewLineNumbers })
        let scroll = try #require(code.subviews.compactMap { $0 as? PreviewTextScrollView }.first)
        #expect(gutter.isHidden)
        #expect(scroll.textView.string == source)

        panel.toggleExpanded()
        content.layoutSubtreeIfNeeded()
        #expect(!gutter.isHidden)
        #expect(gutter.frame.maxX == scroll.frame.minX)
        #expect(scroll.frame.width > 0)

        // Render a known text color to catch a blank document view even
        // when the layout and the text storage are both present.
        scroll.textView.setTextColor(.red, range: NSRange(location: 0, length: source.utf16.count))
        let bitmap = try #require(code.bitmapImageRepForCachingDisplay(in: code.bounds))
        code.cacheDisplay(in: code.bounds, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / code.bounds.width
        let codeStart = Int((scroll.frame.minX + 12) * scale)
        let codeEnd = min(bitmap.pixelsWide, codeStart + Int(140 * scale))
        let rows = min(bitmap.pixelsHigh, Int(65 * scale))
        let textIsVisible = (0..<rows).contains { y in
            (codeStart..<codeEnd).contains { x in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                return color.redComponent > color.greenComponent + 0.4 && color.redComponent > color.blueComponent + 0.4
            }
        }
        #expect(textIsVisible)

        let header = try #require(content.subviews.compactMap { $0 as? NSStackView }.first)
        let buttons = header.arrangedSubviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        #expect(buttons.compactMap(\.toolTip) == ["Save a copy", "Shrink preview", "Close preview"])
        // Check the rendered panel too: the code can draw over the toolbar
        // even while AppKit still reports all three buttons as visible.
        let panelBitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: panelBitmap)
        let panelScale = CGFloat(panelBitmap.pixelsWide) / content.bounds.width
        for button in buttons {
            let rect = button.convert(button.bounds.insetBy(dx: 4, dy: 4), to: content)
            let columns = Int(rect.minX * panelScale)..<Int(rect.maxX * panelScale)
            let rows = Int((content.bounds.maxY - rect.maxY) * panelScale)..<Int((content.bounds.maxY - rect.minY) * panelScale)
            var darkest: CGFloat = 1
            var lightest: CGFloat = 0
            for y in rows {
                for x in columns {
                    guard let color = panelBitmap.colorAt(x: x, y: y)?.usingColorSpace(.genericGray) else { continue }
                    darkest = min(darkest, color.whiteComponent)
                    lightest = max(lightest, color.whiteComponent)
                }
            }
            #expect(lightest - darkest > 0.1, "\(button.toolTip ?? "Preview button") must be visible in the rendered header")
        }

        panel.toggleExpanded()
        #expect(gutter.isHidden)
    }
}
