import AppKit
import Testing
@testable import Ghostty

@Suite
struct FilePreviewRulesTests {
    @Test func eachFormatOffersOnlyItsCompatibleRenderers() {
        let rules = FilePreviewRules()
        #expect(rules.renderers(for: "py") == [.hidden, .text, .code])
        #expect(rules.renderers(for: "json") == [.hidden, .text, .code])
        let mappedExtensions = rules.extensions.filter { FilePreviewRules.codeLanguage(forPath: "sample.\($0)") != nil }
        #expect(!mappedExtensions.isEmpty)
        #expect(mappedExtensions.allSatisfy { rules.renderer(for: $0) == .code })
        #expect(FilePreviewRules.codeLanguage(forPath: "/tmp/data.json") == "json")
        #expect(FilePreviewRules.codeLanguage(forPath: "/tmp/data.xml") == "xml")
        #expect(FilePreviewRules.codeLanguage(forPath: "~/sources/lib.RS") == "rust")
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
        settings.setPreviewRenderer(.text, for: "py")
        settings.setPreviewRenderer(.text, for: "json")
        settings.addPreviewExtension(".projectconfig")
        settings.setPreviewRenderer(.text, for: "projectconfig")

        let reloaded = RemotePreviewSettings(preferences: defaults).fileRules
        #expect(reloaded.renderer(for: "mp4") == .video)
        #expect(reloaded.renderer(for: "jpg") == .image)
        #expect(reloaded.renderer(for: "py") == .text)
        #expect(reloaded.renderer(for: "json") == .text)
        #expect(reloaded.renderer(for: "markdown") == .markdown)
        #expect(reloaded.extensions.contains("projectconfig"))
        #expect(MediaFilePreview.clipboardFilePath(from: "./report.md", rules: reloaded)?.renderer == .text)
        #expect(MediaFilePreview.clipboardFilePath(from: "/tmp/report.md", rules: reloaded)?.renderer == .text)
        #expect(MediaFilePreview.localURL(from: "/tmp/report.md", workingDirectory: nil, rules: reloaded)?.path == "/tmp/report.md")
        #expect(MediaFilePreview.clipboardFilePath(from: "/tmp/image.png", rules: reloaded) == nil)
        #expect(MediaFilePreview.clipboardFilePath(from: "user.projectconfig", rules: reloaded)?.renderer == .text)
        #expect(MediaFilePreview.clipboardFilePath(from: "./app.c", rules: reloaded)?.renderer == .code)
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

    @MainActor @Test func standaloneCodeFilesUseTheSharedHighlighter() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let preview = MediaFilePreview()
        defer { preview.dismiss() }
        let fixtures = [
            ("py", "def greet():\n    return 'hello'\n", "def"),
            ("c", "int answer(void) {\n    return 42;\n}\n", "return"),
            ("sh", "if true; then\n    echo hello\nfi\n", "if"),
            ("json", "{\n  \"enabled\": true\n}\n", "true"),
            ("xml", "<root enabled=\"true\" />\n", "root"),
        ]
        for (ext, source, keyword) in fixtures {
            let file = directory.appendingPathComponent("sample.\(ext)")
            try source.write(to: file, atomically: true, encoding: .utf8)
            #expect(preview.showLocal(file, relativeTo: nil))
            let view = try await waitForText(in: preview)
            #expect(view.string == source)
            #expect(!view.isEditable)

            let position = (source as NSString).range(of: keyword).location
            let deadline = ContinuousClock.now + .seconds(3)
            var highlighted = false
            while .now < deadline {
                if let color = view.textStorage?.attribute(.foregroundColor, at: position, effectiveRange: nil) as? NSColor,
                   color != .textColor {
                    highlighted = true
                    break
                }
                try await Task.sleep(for: .milliseconds(25))
            }
            #expect(highlighted, "\(ext) should use the Code Preview renderer")
        }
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
