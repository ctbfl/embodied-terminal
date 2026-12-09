import AppKit
import Testing
@testable import Ghostty

@Suite
struct RemoteFilePreviewTests {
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

    @Test func permissionDenialIsNotTreatedAsAMissingLocalFile() {
        #expect(MediaFilePreview.isMissingFile(CocoaError(.fileReadNoSuchFile)))
        #expect(!MediaFilePreview.isMissingFile(CocoaError(.fileReadNoPermission)))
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
