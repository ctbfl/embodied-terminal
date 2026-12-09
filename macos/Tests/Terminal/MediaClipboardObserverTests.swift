import AppKit
import Testing
@testable import Ghostty

@MainActor @Suite
struct MediaClipboardObserverTests {
    @Test func previewStartsWithTheNextCopyAfterEachStart() {
        let pasteboard = NSPasteboard(name: .init("media-clipboard-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        #expect(pasteboard.setString("/tmp/before-launch.png", forType: .string))

        let observer = MediaClipboardObserver(pasteboard: pasteboard)
        defer { observer.stop() }
        var previews: [String?] = []
        observer.onChange = { text, _ in previews.append(text) }

        observer.start()
        observer.poll()
        #expect(previews.isEmpty)

        pasteboard.clearContents()
        #expect(pasteboard.setString("/tmp/first-copy.png", forType: .string))
        observer.poll()
        #expect(previews == ["/tmp/first-copy.png"])

        observer.stop()
        pasteboard.clearContents()
        #expect(pasteboard.setString("/tmp/copied-while-disabled.png", forType: .string))
        observer.start()
        observer.poll()
        #expect(previews == ["/tmp/first-copy.png"])

        pasteboard.clearContents()
        #expect(pasteboard.setString("/tmp/copied-after-restart.png", forType: .string))
        observer.poll()
        observer.poll()
        #expect(previews == ["/tmp/first-copy.png", "/tmp/copied-after-restart.png"])
    }

    @Test func delayedContentIsDeliveredOnlyForNewCopies() {
        let pasteboard = NSPasteboard(name: .init("media-clipboard-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let oldRevision = pasteboard.declareTypes([.string], owner: nil)

        let observer = MediaClipboardObserver(pasteboard: pasteboard)
        defer { observer.stop() }
        var previews: [String?] = []
        observer.onChange = { text, _ in previews.append(text) }
        observer.start()

        #expect(pasteboard.setString("/tmp/old-delayed-copy.png", forType: .string))
        #expect(pasteboard.changeCount == oldRevision)
        observer.poll()
        #expect(previews.isEmpty)

        let newRevision = pasteboard.declareTypes([.string], owner: nil)
        observer.poll()
        #expect(previews == [nil])

        #expect(pasteboard.setString("/tmp/new-delayed-copy.png", forType: .string))
        #expect(pasteboard.changeCount == newRevision)
        observer.poll()
        observer.poll()
        #expect(previews == [nil, "/tmp/new-delayed-copy.png"])
    }
}
