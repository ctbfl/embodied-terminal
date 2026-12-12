import AppKit
import AVKit
import Testing
@testable import Ghostty

@MainActor @Suite
struct MarkdownVideoTests {
    private var movie: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/media/demo.mp4")
    }

    private func render(_ source: String, origin: MarkdownPreviewDocument.Origin? = nil,
                        width: CGFloat = 680, height: CGFloat = 500) async throws -> PreviewTextScrollView {
        let doc = try MarkdownPreviewDocument(source: source, origin: origin ?? .local(movie.deletingLastPathComponent().appendingPathComponent("results.md")))
        let view = try #require(MarkdownPreviewView.make(document: doc, automaticWebImages: false) as? PreviewTextScrollView)
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        await view.layoutTask?.value
        view.layoutSubtreeIfNeeded()
        view.textView.setFrameSize(NSSize(width: width, height: height))
        let container = try #require(view.textView.textContainer)
        view.textView.layoutManager?.ensureLayout(for: container)
        return view
    }

    private func clips(_ scroll: PreviewTextScrollView) throws -> [(Int, MarkdownVideoAttachment)] {
        let storage = try #require(scroll.textView.textStorage)
        var entries: [(Int, MarkdownVideoAttachment)] = []
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { item, range, _ in
            if let item = item as? MarkdownVideoAttachment { entries.append((range.location, item)) }
        }
        return entries
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(8)
        while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(predicate())
    }

    @Test func nativeAndHTMLVideoSourcesRespectTheDocumentOrigin() async throws {
        let source = SSHFileTransfer.Source(alias: "lab", route: .init(socket: "/tmp/example", relayTarget: nil), shellPID: 10)
        let view = try await render("""
        ![](./trial%201.MP4?version=2#t=4)

        - ![absolute](/output/clip.mp4)

        <video controls src="~/sample.mp4"></video>

        <video controls>
          <source src="demo.webm" type="video/webm">
          <source src='assets/demo.mp4' type='video/mp4'>
        </video>

        <video src="https://example.org/clip.mp4?x=1&amp;y=2" controls></video>
        """, origin: .remote(source, "/runs/report.md"))
        let items = try clips(view)
        try #require(items.count == 5)
        #expect(items[0].1.source == .remote(source, "/runs/./trial 1.MP4"))
        #expect(items[1].1.source == .remote(source, "/output/clip.mp4"))
        #expect(items[2].1.source == .remote(source, "~/sample.mp4"))
        #expect(items[3].1.source == .remote(source, "/runs/assets/demo.mp4"))
        let url = try #require(URL(string: "https://example.org/clip.mp4?x=1&y=2"))
        #expect(items[4].1.source == .web(url))
        #expect(view.markdownVideo == nil && view.markdownImages?.isLoading == false)
    }

    @Test func noProbingOfOtherLinksOrCodeExamples() async throws {
        let inline = String(UnicodeScalar(96))
        let view = try await render("""
        https://github.com/user-attachments/assets/abc

        [demo](https://example.org/download?file=movie.mp4)

        <video src="https://example.org/stream"></video>

        [mov](https://example.org/demo.mov)

        \(inline)<video src="a.mp4"></video>\(inline)

        ~~~html
        <video src="example.mp4"></video>
        ![example](demo.mp4)
        ~~~
        """)
        #expect(try clips(view).isEmpty)
        #expect(view.markdownVideo == nil && view.markdownImages?.isLoading == false)
        let storage = try #require(view.textView.textStorage)
        #expect(storage.string.contains("<video src=\"example.mp4\"></video>"))
        #expect(storage.string.contains("<video src=\"a.mp4\"></video>"))
        #expect(storage.string.contains("![example](demo.mp4)"))
        #expect(storage.attribute(.link, at: 0, effectiveRange: nil) != nil)
    }

    @Test func adjacentTagsLinkedPostersAndCodeStaySeparate() async throws {
        let view = try await render("""
        <video src="first.mp4" />

        <video controls><source src="second.mp4" type="video/mp4"></video>

        [![](icon.png)](demo.mp4)

        <a href="demo.mp4"><img src="icon.png" alt="Replay"></a>

            <video src="ignored.mp4"></video>
        """)
        try await wait { view.markdownImages?.isLoading == false }
        let items = try clips(view)
        #expect(items.map { $0.1.name } == ["first.mp4", "second.mp4", "demo.mp4", "demo.mp4"])
        #expect(items.compactMap { $0.1.poster }.count == 2)
        #expect(view.textView.string.contains("ignored.mp4"))
    }

    @Test(arguments: [1, 10, 100])
    func idleDocumentCreatesNoPlayersOrTransfers(count: Int) async throws {
        let source = SSHFileTransfer.Source(alias: "lab", route: .init(socket: "/unused", relayTarget: nil), shellPID: 10)
        let markdown = (0..<count).map { "![Test](rollout-\($0).mp4)" }.joined(separator: "\n\n")
        let view = try await render(markdown, origin: .remote(source, "/run/summary.md"))
        #expect(try clips(view).count == count)
        #expect(view.markdownVideo == nil)
        #expect(view.markdownImages?.isLoading == false)
        #expect(view.textView.subviews.isEmpty)
    }

    @Test func posterLinksAndHTMLReuseImagesAndWorkInTables() async throws {
        let view = try await render("""
        [![Cover](icon.png)](demo.mp4)

        <video poster="icon.png" src="demo.mp4"></video>

        | A | B |
        |---|---|
        | ![](demo.mp4) | <video><source src="demo.mp4"></video> |
        """)
        try await wait { view.markdownImages?.isLoading == false }
        let items = try clips(view)
        try #require(items.count == 4)
        let poster = try #require(items[0].1.poster)
        #expect(items[1].1.poster === poster)
        let storage = try #require(view.textView.textStorage)
        let layout = try #require(view.textView.layoutManager)
        let container = try #require(view.textView.textContainer)
        var frames: [CGRect] = []
        for (index, _) in items.suffix(2) {
            let style = try #require(storage.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle)
            #expect(style.textBlocks.first is NSTextTableBlock)
            let glyph = layout.glyphIndexForCharacter(at: index)
            frames.append(layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container))
        }
        #expect(frames[0].width > 100 && frames[0].maxX <= frames[1].minX)
        #expect(frames[1].maxX <= view.textView.bounds.width)
    }

    @Test func linkClickPlaysInlineAndSwitchingOrClosingReleasesPlayer() async throws {
        let view = try await render("[Play the rollout](demo.mp4)\n\n![next](demo.mp4)")
        defer { view.stopVideo() }
        let storage = try #require(view.textView.textStorage)
        let link = try #require(storage.attribute(.link, at: 0, effectiveRange: nil) as? URL)
        #expect(try clips(view).count == 1 && view.markdownVideo == nil)
        try #require(view.textView(view.textView, clickedOnLink: link, at: 0))
        let first = try #require(view.markdownVideo)
        first.playback?.view.player?.isMuted = true
        try await wait { first.ready }
        let firstPlayback = try #require(first.playback)
        let firstFrame = try #require(firstPlayback.view.superview?.frame)
        #expect(firstFrame.width > 300 && firstFrame.height > 150)
        let items = try clips(view)
        try #require(items.count == 2)
        view.play(items[1].1, at: items[1].0)
        #expect(first.playback == nil && firstPlayback.view.player == nil && firstPlayback.view.superview == nil)
        let next = try #require(view.markdownVideo)
        #expect(next !== first)
        view.stopVideo()
        #expect(next.playback == nil && view.markdownVideo == nil)
    }

    @Test func failureKeepsDocumentAndRetryTarget() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let view = try await render("Before\n\n![](latest.mp4)\n\nAfter", origin: .local(folder.appendingPathComponent("notes.md")))
        let item = try #require(try clips(view).first)
        view.play(item.1, at: item.0)
        try await wait { item.1.failed }
        #expect(view.textView.string.contains("After"))
        #expect(view.markdownVideo?.playback == nil)
        try FileManager.default.copyItem(at: movie, to: folder.appendingPathComponent("latest.mp4"))
        view.play(item.1, at: item.0)
        try await wait { view.markdownVideo?.ready == true }
        #expect(!item.1.failed)
        view.stopVideo()
    }

    @Test func compactTableClickExpandsAndPlayerTracksResizeAndScrolling() async throws {
        let panel = MediaPreviewPanel()
        defer { panel.close() }
        let source = "# Clips\n\n|A|B|\n|---|---|\n|![](demo.mp4)|![](demo.mp4)|\n\n" +
            String(repeating: "More results below.\n\n", count: 100)
        let doc = try MarkdownPreviewDocument(source: source, origin: .local(movie))
        let scroll = try #require(MarkdownPreviewView.make(document: doc) as? PreviewTextScrollView)
        await scroll.layoutTask?.value
        panel.begin(filename: "report.md", destination: "example", fallbackScreen: nil)
        panel.showMedia(scroll)
        let body = try #require(panel.contentView)
        body.layoutSubtreeIfNeeded()
        let view = scroll.textView
        let layout = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        let entries = try clips(scroll)
        try #require(entries.count == 2)
        func rect(_ index: Int) -> CGRect {
            let glyph = layout.glyphIndexForCharacter(at: index)
            return layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
                .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
        }
        let first = rect(entries[0].0)
        let second = rect(entries[1].0)
        #expect(first.width > 120 && first.maxX <= second.minX && second.height > 60)
        let center = CGPoint(x: second.midX, y: second.midY)
        try #require(view.videoAction(at: center) != nil)
        let point = view.convert(center, to: nil)
        let hit = try #require(body.hitTest(body.convert(point, from: nil)))
        let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [],
                                                    timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                    eventNumber: 1, clickCount: 1, pressure: 1))
        hit.mouseDown(with: event)
        try #require(panel.expanded)
        let active = try #require(scroll.markdownVideo)
        #expect(active.index == entries[1].0)
        try await wait { active.ready }
        let playback = try #require(active.playback)
        let overlay = try #require(playback.view.superview)
        #expect(overlay.frame.width > second.width)
        panel.setContentSize(NSSize(width: 600, height: 420))
        body.layoutSubtreeIfNeeded()
        let expected = rect(active.index)
        #expect(abs(overlay.frame.midX - expected.midX) < 1 && abs(overlay.frame.width - expected.width) < 1)
        let player = try #require(playback.view.player)
        try await wait { player.rate > 0 }
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 800))
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(player.rate == 0)
        panel.clearMedia()
        #expect(playback.view.player == nil && overlay.superview == nil)
    }

    @Test func loadingAnEarlierImageMovesTheActiveVideoAndKeepsItsTarget() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        try MarkdownImageTests.png(width: 80, height: 80).write(to: dir.appendingPathComponent("figure.png"))
        let source = "![Test figure](figure.png)\n\n![](\(movie.absoluteString))"
        let view = try await render(source, origin: .local(dir.appendingPathComponent("test.md")))
        defer { view.stopVideo() }
        let original = try #require(try clips(view).first)
        view.play(original.1, at: original.0)
        let active = try #require(view.markdownVideo)
        try await wait { view.markdownImages?.isLoading == false && active.ready }
        let updated = try #require(try clips(view).first)
        #expect(active.index == updated.0 && original.1 === updated.1)
        view.layoutSubtreeIfNeeded()
        let overlay = try #require(active.playback?.view.superview)
        #expect(overlay.frame.minY >= 80)
    }
}
