import AppKit
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Ghostty

@Suite
struct RemotePreviewImageTests {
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

        let view = RemotePreviewImageView(frame: CGRect(x: 0, y: 0, width: 500, height: 340))
        view.layoutSubtreeIfNeeded()
        let loaded = await withCheckedContinuation { continuation in
            view.load(url) { continuation.resume(returning: $0) }
        }
        #expect(loaded)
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
