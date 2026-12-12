import AppKit
import ImageIO
import Testing
@testable import Ghostty

@Suite
struct MarkdownImageTests {
    static func png(width: Int = 1200, height: Int = 600) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.85, green: 0.08, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test func remotePathsUseTheOriginalDocumentAndNeverTheLocalDownloadDirectory() throws {
        let source = SSHFileTransfer.Source(alias: "lab", route: .init(socket: "/tmp/example/s", relayTarget: nil), shellPID: 10)
        let origin = MarkdownPreviewDocument.Origin.remote(source, "/project/results/report.md")
        func resolve(_ text: String) throws -> MarkdownImageSource? {
            MarkdownImageSource.resolve(try #require(URL(string: text)), in: origin)
        }
        #expect(try resolve("img/a%20b.png#figure") == .remote(source, "/project/results/img/a b.png"))
        #expect(try resolve("../图.png") == .remote(source, "/project/results/../图.png"))
        #expect(try resolve("/plots/a.png") == .remote(source, "/plots/a.png"))
        #expect(try resolve("file:///tmp/local.png") == .remote(source, "/tmp/local.png"))
        #expect(try resolve("~/image.png") == .remote(source, "~/image.png"))
        for input in ["file://server.example.org/plot.png", "//server.example.org/x.png", "bad%00name", "ftp://example.org/x"] {
            #expect(try resolve(input) == nil)
        }
    }

    @MainActor private func waitForImages(_ loader: MarkdownImageLoader) async throws {
        let end = ContinuousClock.now + .seconds(4)
        while loader.isLoading && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!loader.isLoading)
    }

    @MainActor @Test func localImagesRenderAtTheAvailableWidthWithFallbackAndCode() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Self.png().write(to: folder.appendingPathComponent("red plot.png"))
        let source = """
        ![panel](red%20plot.png)

        ![missing text](gone.png)

        ![][figure]

        [figure]: <red plot.png>

        <img src="red%20plot.png" width="100%" alt="Third figure">

        ~~~python
        def example():
            return 42
        print("![literal](x.png)")
        print('<img src="red%20plot.png">')
        ~~~
        """
        let doc = try MarkdownPreviewDocument(source: source, origin: .local(folder.appendingPathComponent("notes.md")))
        let scroll = try #require(MarkdownPreviewView.make(document: doc) as? PreviewTextScrollView)
        await scroll.layoutTask?.value
        try await waitForImages(try #require(scroll.markdownImages))
        let text = scroll.textView
        let storage = try #require(text.textStorage)
        var attachments: [MarkdownImageAttachment] = []
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { item, _, _ in
            if let item = item as? MarkdownImageAttachment { attachments.append(item) }
        }
        try #require(attachments.count == 3)
        #expect(attachments[0].image === attachments[1].image)
        #expect(attachments[1].image === attachments[2].image)
        #expect(storage.string.contains("missing text"))
        #expect(storage.string.contains("![literal](x.png)"))
        #expect(storage.string.contains("<img src=\"red%20plot.png\">"))
        let keyword = (storage.string as NSString).range(of: "return").location
        try #require(keyword != NSNotFound)
        let deadline = ContinuousClock.now + .seconds(4)
        while storage.attribute(.foregroundColor, at: keyword, effectiveRange: nil) as? NSColor == .textColor,
              ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let tint = try #require(storage.attribute(.foregroundColor, at: keyword, effectiveRange: nil) as? NSColor)
        #expect(tint != .textColor)
        let layout = try #require(text.layoutManager)
        let container = try #require(text.textContainer)
        for width in [380.0, 850.0] {
            scroll.frame = CGRect(x: 0, y: 0, width: width, height: 400)
            scroll.layoutSubtreeIfNeeded()
            text.setFrameSize(CGSize(width: width, height: 1200))
            layout.ensureLayout(for: container)
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: 0, length: 1), in: container)
            #expect(rect.width > width - 100 && rect.width <= width)
            #expect(abs(rect.width / rect.height - 2) < 0.1)
            let bounds = CGRect(x: 0, y: 0, width: width, height: min(370, rect.height))
            let image = try #require(text.bitmapImageRepForCachingDisplay(in: bounds))
            text.cacheDisplay(in: bounds, to: image)
            let color = try #require(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
            #expect(color.redComponent > 0.7 && color.greenComponent < 0.3)
        }
    }

    @MainActor @Test func longDocumentPreservesLinksAndBlockFormattingAcrossBatches() async throws {
        let first = "[one](https://example.org/one) [two](https://example.org/two)\n\n"
        let rows = String(repeating: "## Results\n\n**Bold** and normal text.\n\n- Value\n\n", count: 400)
        let document = try MarkdownPreviewDocument(source: first + rows + "Last formula $x^2$")
        let view = try #require(MarkdownPreviewView.make(document: document) as? PreviewTextScrollView)
        await view.layoutTask?.value
        let storage = try #require(view.textView.textStorage)
        #expect(storage.string.hasSuffix("Last formula \u{FFFC}"))
        #expect(storage.string.components(separatedBy: "•  Value").count == 401)
        #expect((storage.attribute(.link, at: 0, effectiveRange: nil) as? URL)?.lastPathComponent == "one")
        #expect((storage.attribute(.link, at: 4, effectiveRange: nil) as? URL)?.lastPathComponent == "two")
    }

    @MainActor @Test(arguments: [false, true])
    func webImagesRespectSavedChoiceAndLoadOnlyOnce(automatic: Bool) async throws {
        let suite = "markdown-web-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = RemotePreviewSettings(preferences: defaults)
        #expect(!settings.automaticallyLoadWebImages)
        settings.automaticallyLoadWebImages = automatic
        let saved = RemotePreviewSettings(preferences: defaults)
        #expect(saved.automaticallyLoadWebImages == automatic)
        let url = try #require(URL(string: "https://example.org/figure.png"))
        var calls = 0
        let loader = MarkdownImageLoader(automatic: saved.automaticallyLoadWebImages) { source, edge in
            #expect(source == .web(url))
            calls += 1
            return try MarkdownImageSource.thumbnail(Self.png(width: 32, height: 24), maxEdge: edge)
        }
        let view = NSTextView(usingTextLayoutManager: false)
        let storage = try #require(view.textStorage)
        for _ in 0..<2 { storage.append(loader.placeholder(for: url, alt: "Test", origin: nil, attributes: [:])) }
        loader.start(in: view)
        if !automatic {
            #expect(!loader.isLoading && calls == 0)
            let link = try #require(storage.attribute(.link, at: 0, effectiveRange: nil) as? URL)
            #expect(loader.textView(view, clickedOnLink: link, at: 0))
        }
        try await waitForImages(loader)
        #expect(calls == 1)
        #expect(storage.string == "\u{FFFC}\u{FFFC}")
        #expect(storage.attribute(.link, at: 0, effectiveRange: nil) == nil)
    }

    @MainActor @Test func embeddedImagesHaveABoundedSizeAndTablesPreserveImages() async throws {
        let base64 = try Self.png(width: 2100, height: 1050).base64EncodedString()
        let source = "| Result |\n|---|\n| ![chart](data:image/png;base64,\(base64)) |"
        let view = try #require(MarkdownPreviewView.make(document: MarkdownPreviewDocument(source: source)) as? PreviewTextScrollView)
        await view.layoutTask?.value
        try await waitForImages(try #require(view.markdownImages))
        let storage = try #require(view.textView.textStorage)
        let position = (storage.string as NSString).range(of: "\u{FFFC}").location
        try #require(position != NSNotFound)
        let image = try #require(storage.attribute(.attachment, at: position, effectiveRange: nil) as? MarkdownImageAttachment)
        #expect(image.image?.size == CGSize(width: 1600, height: 800))
        let style = try #require(storage.attribute(.paragraphStyle, at: position, effectiveRange: nil) as? NSParagraphStyle)
        #expect(style.textBlocks.first is NSTextTableBlock)
    }
}
