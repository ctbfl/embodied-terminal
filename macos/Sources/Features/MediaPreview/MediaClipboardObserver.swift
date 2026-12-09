import AppKit

/// Observes new pasteboard revisions independently of the source app.
@MainActor
final class MediaClipboardObserver {
    var onChange: (@MainActor (String?, [URL]) -> Void)?

    private let pasteboard: NSPasteboard
    private var lastChange: Int?
    private var lastTypes: [NSPasteboard.PasteboardType]?
    private var waitingForContent = false
    private var timer: Timer?

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    func start() {
        guard timer == nil else { return }
        // Only record the revision already on the pasteboard when observation begins.
        lastChange = pasteboard.changeCount
        lastTypes = nil
        waitingForContent = false

        let poller = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        poller.tolerance = 0.02
        timer = poller
        RunLoop.main.add(poller, forMode: .common)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func poll() {
        let revision = pasteboard.changeCount
        guard revision != lastChange || lastTypes != nil else { return }
        let types = pasteboard.types ?? []
        let changed = revision != lastChange || types != lastTypes
        guard changed || waitingForContent else { return }

        // Pasteboard writers can declare types before making content available.
        let hasFileURLs = types.contains(.fileURL)
        let text = hasFileURLs ? nil : pasteboard.string(forType: .string)
        let files = hasFileURLs ? pasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? [] : []
        guard revision == pasteboard.changeCount else { return }
        let hasContent = text != nil || !files.isEmpty
        let receivedDelayedContent = waitingForContent && hasContent
        lastChange = revision
        lastTypes = types
        waitingForContent = !hasContent && (types.contains(.string) || types.contains(.fileURL))
        if changed || receivedDelayedContent { onChange?(text, files) }
    }
}
