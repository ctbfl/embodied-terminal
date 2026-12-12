import AppKit
import Testing
@testable import Ghostty

@Suite
struct RemoteFilePreviewTests {
    @MainActor @Test func remoteClipboardPreviewShowsLoadingBeforeIOAndCleansUpOnCancel() throws {
        let preview = MediaFilePreview()
        defer { preview.dismiss() }
        let route = SSHFileTransfer.Route(socket: "/tmp/absent-\(UUID().uuidString)/s", relayTarget: nil)
        let source = SSHFileTransfer.Source(alias: "lab.example.org", route: route, shellPID: 9)
        let selection = try #require(MediaFilePreview.clipboardFilePath(from: "/reports/results.pdf"))
        preview.showClipboardFile(selection, source: source, relativeTo: nil) { true }
        let panel = try #require(NSApp.windows.first { $0.delegate === preview } as? MediaPreviewPanel)
        #expect(panel.isVisible && panel.isLoading && !panel.isKeyWindow)
        panel.toggleExpanded()
        #expect(!panel.expanded)
        preview.cancelPendingPreview()
        #expect(!panel.isVisible && !panel.isLoading)
    }

    @MainActor @Test func firstPageKeepsProgressUntilTheFullDocumentArrives() throws {
        let panel = MediaPreviewPanel()
        defer { panel.close() }
        let page = try MarkdownMediaSource.thumbnail(MarkdownImageTests.png(), maxEdge: 808)
        panel.showLoading()
        panel.begin(filename: "report.pdf", destination: "lab", fallbackScreen: nil)
        panel.showFirstPage(page)
        #expect(panel.isLoading)
        panel.showMedia(NSView())
        #expect(!panel.isLoading)
        panel.showLoading()
        panel.showMessage("Failed to load")
        #expect(!panel.isLoading)
    }

    @Test func acceptsAnAbsoluteMediaPathWithLiteralUnicodeAndPunctuation() {
        let path = "/tmp/caf\u{e9} + @100%.png"
        #expect(MediaFilePreview.clipboardFilePath(from: path)?.path == path)
    }

    @Test(arguments: ["remote.example.org:/tmp/file.png", "/tmp/not-media.zip"])
    func ignoresUnsupportedClipboardPaths(_ text: String) {
        #expect(MediaFilePreview.clipboardFilePath(from: text) == nil)
    }

    @Test func acceptsLiteralLocalPathsAndExplicitFileURLs() throws {
        let base = "/tmp/test output"
        let file = try #require(MediaFilePreview.localURL(from: "./plot [1].png", workingDirectory: base))
        #expect(file.standardizedFileURL.path == "/tmp/test output/plot [1].png")
        #expect(MediaFilePreview.explicitLocalURL(from: "file:///tmp/example%20plot.png")?.path == "/tmp/example plot.png")
        #expect(MediaFilePreview.explicitLocalURL(from: "file://server.example.org/tmp/plot.png") == nil)
        #expect(MediaFilePreview.explicitLocalURL(from: "/tmp/plot.png") == nil)
        #expect(MediaFilePreview.localURL(from: "./plot.png", workingDirectory: nil) == nil)
        #expect(MediaFilePreview.localURL(from: "~/plot.png", workingDirectory: nil)?.lastPathComponent == "plot.png")
    }

    @Test func previewsFileLinksWithEscapedPathsAndDocumentLocations() {
        #expect(MediaFilePreview.mediaLinkURL(from: "file:///tmp/my%20plot.png")?.path == "/tmp/my plot.png")
        #expect(MediaFilePreview.mediaLinkURL(from: "file:///tmp/report.md#L12")?.path == "/tmp/report.md")
        #expect(MediaFilePreview.mediaLinkURL(from: "file://localhost/tmp/report.md:12:4")?.path == "/tmp/report.md")
        #expect(MediaFilePreview.mediaLinkURL(from: "file:///tmp/robot%20%231.mp4")?.path == "/tmp/robot #1.mp4")
    }

    @Test(arguments: [
        "https://example.org/plot.png",
        "file://server.example.org/tmp/plot.png",
        "file:plot.png",
        "file:///tmp/report.md?raw=true",
        "file:///tmp/report%0A.md",
        "file:///tmp/report%E2%80%AE.md",
        "file:///tmp/payload.command:12",
        "file:///tmp/report.md%3A12",
    ])
    func rejectsUnsupportedOrUnsafeMediaLinks(_ target: String) {
        #expect(MediaFilePreview.mediaLinkURL(from: target) == nil)
    }

    @MainActor @Test func automaticPreviewDefaultsToEnabledAndRemembersOptOut() throws {
        let suite = "media-preview-settings-test-\(UUID().uuidString)"
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }

        let settings = RemotePreviewSettings(preferences: preferences)
        #expect(settings.automaticPreview)

        settings.automaticPreview = false
        #expect(!RemotePreviewSettings(preferences: preferences).automaticPreview)
    }

    @MainActor @Test func aFinderFileTakesPrecedenceOverClipboardText() {
        let pasteboard = NSPasteboard(name: .init("media-preview-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let file = URL(fileURLWithPath: "/tmp/local plot.png")
        let item = NSPasteboardItem()
        item.setString("/tmp/other-plot.png", forType: .string)
        item.setString(file.absoluteString, forType: .fileURL)
        #expect(pasteboard.writeObjects([item]))

        let observer = MediaClipboardObserver(pasteboard: pasteboard)
        var changed = false
        observer.onChange = { text, files in
            changed = true
            #expect(text == nil)
            #expect(files.map(\.path) == [file.path])
        }
        observer.poll()
        #expect(changed)
    }

    @MainActor @Test func localPreviewLeavesTheOriginalFileInPlace() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("preview.png")
        let png = try #require(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGOwKDjwHwAEtAJoSYD9GQAAAABJRU5ErkJggg=="))
        try png.write(to: file)

        let preview = MediaFilePreview()
        #expect(preview.showLocal(file, relativeTo: nil))
        preview.dismiss()
        #expect(try Data(contentsOf: file) == png)
    }
}
