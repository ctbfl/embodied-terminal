import AppKit
import Testing
@testable import Ghostty

@Suite
struct FilePreviewRulesTests {
    @Test func eachFormatOffersOnlyItsCompatibleRenderers() {
        let rules = FilePreviewRules()
        #expect(rules.renderers(for: "py") == [.hidden, .text])
        #expect(rules.renderers(for: "json") == [.hidden, .text])
        #expect(rules.renderers(for: "md") == [.text, .markdown])
        #expect(rules.renderers(for: "jpg") == [.hidden, .image])
        #expect(rules.renderers(for: "mp4") == [.hidden, .video])
        #expect(rules.renderer(forPath: "/tmp/report.md") == .markdown)
        #expect(rules.renderer(forPath: "/tmp/clip.mp4") == .video)
    }

    @MainActor @Test func overridesPersistAndApplyToBothLocalAndRemotePaths() throws {
        let suite = "file-preview-rules-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = RemotePreviewSettings(preferences: defaults)
        settings.setPreviewRenderer(.text, for: ".MD")
        settings.setPreviewRenderer(.hidden, for: "png")
        settings.setPreviewRenderer(.text, for: "mp4")
        settings.addPreviewExtension(".projectconfig")
        settings.setPreviewRenderer(.text, for: "projectconfig")

        let reloaded = RemotePreviewSettings(preferences: defaults).fileRules
        #expect(reloaded.renderer(for: "mp4") == .video)
        #expect(reloaded.renderer(for: "jpg") == .image)
        #expect(reloaded.renderer(for: "markdown") == .markdown)
        #expect(reloaded.extensions.contains("projectconfig"))
        #expect(MediaFilePreview.clipboardFilePath(from: "./report.md", rules: reloaded)?.renderer == .text)
        #expect(MediaFilePreview.clipboardFilePath(from: "/tmp/report.md", rules: reloaded)?.renderer == .text)
        #expect(MediaFilePreview.localURL(from: "/tmp/report.md", workingDirectory: nil, rules: reloaded)?.path == "/tmp/report.md")
        #expect(MediaFilePreview.clipboardFilePath(from: "/tmp/image.png", rules: reloaded) == nil)
        #expect(MediaFilePreview.clipboardFilePath(from: "user.projectconfig", rules: reloaded)?.renderer == .text)
    }

    @Test func addingAnUnknownTypeLeavesItDisabledUntilConfigured() {
        var rules = FilePreviewRules()
        #expect(rules.renderer(forPath: "names.custompreview") == nil)
        rules.addExtension(" .CUSTOMPREVIEW ")
        #expect(rules.extensions.contains("custompreview"))
        #expect(rules.renderer(for: "custompreview") == .hidden)
        #expect(MediaFilePreview.clipboardFilePath(from: "names.custompreview", rules: rules) == nil)
        rules.setRenderer(.text, for: "custompreview")
        #expect(MediaFilePreview.explicitLocalURL(from: "file:///tmp/names.custompreview", rules: rules)?.path == "/tmp/names.custompreview")
    }

    @MainActor @Test func localMarkdownPreviewUsesTheConfiguredRenderer() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sample.md")
        try "# Heading".write(to: file, atomically: true, encoding: .utf8)
        let preview = MediaFilePreview()
        defer { preview.dismiss() }

        var rules = FilePreviewRules()
        rules.setRenderer(.text, for: "md")
        #expect(preview.showLocal(file, relativeTo: nil, rules: rules))
        let literal = try await waitForText(in: preview)
        #expect(literal.string == "# Heading")
        #expect(!literal.isEditable)

        rules.setRenderer(.markdown, for: "md")
        #expect(preview.showLocal(file, relativeTo: nil, rules: rules))
        let rendered = try await waitForText(in: preview)
        #expect(rendered.string == "Heading")
    }

    @MainActor private func waitForText(in preview: MediaFilePreview) async throws -> NSTextView {
        func textView(in view: NSView) -> NSTextView? {
            if let scroll = view as? NSScrollView { return scroll.documentView as? NSTextView }
            return view.subviews.lazy.compactMap(textView(in:)).first
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while .now < deadline {
            if let panel = NSApp.windows.first(where: { $0.delegate === preview }),
               let content = panel.contentView, let view = textView(in: content) {
                return view
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw CocoaError(.fileReadUnknown)
    }
}
