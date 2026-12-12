import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Ghostty

@Suite
struct RemotePreviewImageTests {
    @MainActor private func waitForDetail(_ view: CompactImageView) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while view.isRefining, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!view.isRefining)
    }

    @MainActor @Test func compactPreviewRefinesInPlaceAndSharesTheBitmapWhenExpanded() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("chart.png")
        try MarkdownImageTests.png(width: 3200, height: 1600).write(to: file)
        let panel = MediaPreviewPanel()
        defer { panel.close() }
        let compact = CompactImageView(try #require(CompactImage(file)), file: file)
        panel.begin(filename: "chart.png", destination: "lab", fallbackScreen: nil)
        panel.showMedia(compact, file: file, supportsImageZoom: true)
        panel.contentView?.layoutSubtreeIfNeeded()
        let frame = compact.frame
        let first = compact.bitmap
        #expect(frame.width > 0 && frame.width <= 420 && frame.height > 0 && frame.height <= 260)
        #expect(compact.decodedEdge == 840 && compact.isRefining)
        try await waitForDetail(compact)
        panel.contentView?.layoutSubtreeIfNeeded()
        #expect(!panel.expanded && !panel.isKeyWindow && !panel.isLoading)
        #expect(compact.frame == frame)
        #expect(compact.bitmap !== first && compact.bitmap.width == 2560 && compact.bitmap.height == 1280)
        panel.toggleExpanded()
        let expanded = try #require(compact.superview?.subviews.compactMap { $0 as? RemotePreviewImageView }.first)
        #expect(expanded.decodedEdge == 2560)
        expanded.layoutSubtreeIfNeeded()
        expanded.actualSize()
        let deadline = ContinuousClock.now + .seconds(3)
        while expanded.decodedEdge < 3200 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(expanded.decodedEdge == 3200)
        panel.toggleExpanded()
        #expect(!compact.isHidden && compact.decodedEdge == 2560 && !compact.isRefining)
    }

    @MainActor @Test func expandingDuringRefinementPreservesPanAndZoom() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("plot.png")
        try MarkdownImageTests.png(width: 1800, height: 950).write(to: file)
        let compact = CompactImageView(try #require(CompactImage(file)), file: file)
        let expanded = RemotePreviewImageView(frame: CGRect(x: 0, y: 0, width: 450, height: 300))
        expanded.layoutSubtreeIfNeeded()
        compact.display(in: expanded)
        expanded.actualSize()
        expanded.pan(to: CGPoint(x: 130, y: 70))
        let origin = expanded.scrollOrigin
        let frame = expanded.imageFrame
        #expect(expanded.decodedEdge == 840 && origin != .zero)
        try await waitForDetail(compact)
        #expect(expanded.decodedEdge == 1800 && compact.decodedEdge == 1800)
        #expect(expanded.scale == 1 && expanded.scrollOrigin == origin && expanded.imageFrame == frame)
    }

    @MainActor @Test func replacingOrClosingCancelsRefinementAndSmallImagesUseOnePass() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("latest.png")
        try MarkdownImageTests.png().write(to: file)
        let panel = MediaPreviewPanel()
        defer { panel.close() }
        let old = CompactImageView(try #require(CompactImage(file)), file: file)
        panel.showMedia(old, file: file, supportsImageZoom: true)
        #expect(old.isRefining)
        try MarkdownImageTests.png(width: 200, height: 100).write(to: file, options: .atomic)
        let small = CompactImageView(try #require(CompactImage(file)), file: file)
        panel.showMedia(small, file: file, supportsImageZoom: true)
        #expect(!old.isRefining && !small.isRefining)
        try await Task.sleep(for: .milliseconds(180))
        #expect(old.decodedEdge == 840 && small.decodedEdge == 200)
        #expect(old.superview == nil && small.superview != nil)
        try MarkdownImageTests.png().write(to: file, options: .atomic)
        let last = CompactImageView(try #require(CompactImage(file)), file: file)
        panel.showMedia(last, file: file, supportsImageZoom: true)
        panel.clearMedia()
        #expect(!last.isRefining && last.superview == nil)
    }

    @MainActor @Test func originalImageCanZoomAndPanWithoutResizingTheView() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("sample.png")
        let context = try #require(CGContext(data: nil, width: 1600, height: 900, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.4, green: 0.6, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1600, height: 900))
        let image = try #require(context.makeImage())
        let encoder = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(encoder, image, nil)
        #expect(CGImageDestinationFinalize(encoder))
        let compact = try #require(CompactImage(url)).thumbnail
        #expect(compact.width == 840 && compact.height <= 473)

        let view = RemotePreviewImageView(frame: CGRect(x: 0, y: 0, width: 500, height: 340))
        view.layoutSubtreeIfNeeded()
        let loaded = await withCheckedContinuation { continuation in
            view.load(url) { continuation.resume(returning: $0) }
        }
        #expect(loaded)
        #expect(view.decodedEdge == 1200)
        view.layoutSubtreeIfNeeded()
        let originalBounds = view.bounds
        let fittedWidth = view.imageFrame.width
        #expect(fittedWidth > 0)

        view.zoom(by: 3)
        #expect(view.imageFrame.width > fittedWidth)
        #expect(view.bounds == originalBounds)
        let scroll = try #require(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let document = try #require(scroll.documentView)
        view.pan(to: CGPoint(x: 100, y: 80))
        let beforeDrag = view.scrollOrigin
        let down = try #require(mouse(.leftMouseDown, at: CGPoint(x: 150, y: 120)))
        let drag = try #require(mouse(.leftMouseDragged, at: CGPoint(x: 110, y: 150)))
        let up = try #require(mouse(.leftMouseUp, at: CGPoint(x: 110, y: 150)))
        document.mouseDown(with: down)
        document.mouseDragged(with: drag)
        document.mouseUp(with: up)
        #expect(view.scrollOrigin.x == beforeDrag.x + 40)
        #expect(view.scrollOrigin.y == beforeDrag.y + 30)

        view.actualSize()
        let deadline = ContinuousClock.now + .seconds(3)
        while view.decodedEdge < 1600 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(view.decodedEdge == 1600)
        #expect(view.scale == 1)
        #expect(view.imageFrame.width == 1600)
        view.fitToWindow()
        #expect(view.imageFrame.width == fittedWidth)
        #expect(view.scrollOrigin == .zero)
    }

    @Test func saveCopiesOriginalBytesEvenAfterThePreviewIsCleared() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.png")
        let destination = folder.appendingPathComponent("saved.png")
        let bytes = Data(repeating: 0xca, count: 600 * 1024)
        try bytes.write(to: source)
        try Data("previous file".utf8).write(to: destination)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try FileManager.default.removeItem(at: source)

        try MediaPreviewPanel.saveCopy(from: input, to: destination)
        #expect(try Data(contentsOf: destination) == bytes)
    }

    @Test func saveCreatesANewDestination() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.png")
        let destination = folder.appendingPathComponent("new name.png")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: source)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }

        try MediaPreviewPanel.saveCopy(from: input, to: destination)
        #expect(try Data(contentsOf: destination) == bytes)
        #expect(try Data(contentsOf: source) == bytes)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func mouse(_ type: NSEvent.EventType, at point: CGPoint) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                           windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    }
}
