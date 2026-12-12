import AppKit
import AVKit
import Quartz

/// Cursor-anchored preview card. The compact card leaves focus with the source app.
final class MediaPreviewPanel: NSPanel {
    struct RemoteCopy {
        let filename: String
        let isAudio: Bool
        let save: @Sendable (URL) async throws -> Void
    }

    private static let compactSize = NSSize(width: 420, height: 260)

    private let filenameLabel = NSTextField(labelWithString: "")
    private let hostLabel = NSTextField(labelWithString: "")
    private let expandButton = NSButton()
    private let downloadButton = NSButton()
    private let body = NSView()
    private let clickSurface = ExpandSurface()
    private var media: NSView?
    private var mediaFile: URL?
    private var remoteCopy: RemoteCopy?
    private var supportsImageZoom = false
    private var imagePreview: RemotePreviewImageView?
    private var progress: NSProgressIndicator?
    private var anchor = NSPoint.zero
    private var availableFrame = NSRect.zero

    private(set) var expanded = false
    override var canBecomeKey: Bool { expanded }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(origin: .zero, size: Self.compactSize),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isMovableByWindowBackground = true

        let card = NSVisualEffectView()
        card.material = .popover
        card.blendingMode = .behindWindow
        card.state = .active
        card.wantsLayer = true
        card.layer?.cornerRadius = 14
        card.layer?.masksToBounds = true
        contentView = card

        filenameLabel.font = .systemFont(ofSize: 11, weight: .medium)
        filenameLabel.lineBreakMode = .byTruncatingMiddle
        filenameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hostLabel.font = .systemFont(ofSize: 11)
        hostLabel.textColor = .secondaryLabelColor
        hostLabel.lineBreakMode = .byTruncatingMiddle
        hostLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 130).isActive = true

        expandButton.target = self
        expandButton.action = #selector(toggleExpanded)
        downloadButton.target = self
        downloadButton.action = #selector(saveMedia)
        downloadButton.image = NSImage(systemSymbolName: "square.and.arrow.down", accessibilityDescription: "Save a copy")
        downloadButton.toolTip = "Save a copy"
        downloadButton.setAccessibilityLabel("Save a copy")
        let closeButton = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close preview")!,
                                   target: self, action: #selector(closePreview))
        closeButton.toolTip = "Close preview"
        for button in [downloadButton, expandButton, closeButton] {
            button.isBordered = false
            button.bezelStyle = .inline
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
            button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        }

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [filenameLabel, spacer, hostLabel, downloadButton, expandButton, closeButton])
        header.spacing = 6
        header.translatesAutoresizingMaskIntoConstraints = false
        body.translatesAutoresizingMaskIntoConstraints = false
        body.clipsToBounds = true
        card.addSubview(header)
        card.addSubview(body)
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: card.topAnchor, constant: 6),
            header.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
            header.heightAnchor.constraint(equalToConstant: 26),
            body.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            body.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 8),
            body.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -8),
            body.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -8),
        ])

        clickSurface.onClick = { [weak self] point in
            guard let self else { return }
            let scroll = self.media as? PreviewTextScrollView
            let play = scroll.flatMap { $0.textView.videoAction(at: $0.textView.convert(point, from: nil)) }
            self.toggleExpanded()
            if let play {
                self.contentView?.layoutSubtreeIfNeeded()
                play()
            }
        }
        body.addSubview(clickSurface)
        fillBody(with: clickSurface)
        updateControls()
    }

    func begin(filename: String, destination: String, fallbackScreen: NSScreen?, anchoredAt location: NSPoint? = nil) {
        filenameLabel.stringValue = filename
        filenameLabel.toolTip = filename
        hostLabel.stringValue = destination
        hostLabel.toolTip = destination
        expanded = false
        if isKeyWindow { resignKey() }
        anchor = location ?? NSEvent.mouseLocation
        availableFrame = (NSScreen.screens.first { $0.frame.contains(anchor) } ?? fallbackScreen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        resizeForMode()
        updateControls()
        orderFrontRegardless()
    }

    var isLoading: Bool { progress != nil }

    func showLoading() {
        let placeholder = NSView()
        show(placeholder, expandable: false)
        showSpinner(in: placeholder, centered: true)
    }

    private func showSpinner(in view: NSView, centered: Bool) {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = centered ? .regular : .small
        spinner.isIndeterminate = true
        spinner.setAccessibilityLabel("Loading preview")
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)
        NSLayoutConstraint.activate(centered ? [
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ] : [
            spinner.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            spinner.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
        ])
        spinner.startAnimation(nil)
        progress = spinner
    }

    func showMessage(_ message: String) {
        let placeholder = NSView()
        let label = NSTextField(wrappingLabelWithString: message)
        label.font = .systemFont(ofSize: 12)
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        label.maximumNumberOfLines = 8
        label.translatesAutoresizingMaskIntoConstraints = false
        placeholder.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: placeholder.centerYAnchor),
            label.leadingAnchor.constraint(equalTo: placeholder.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: placeholder.trailingAnchor, constant: -16),
        ])
        show(placeholder, expandable: false)
    }

    func showFirstPage(_ image: CGImage) {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyDown
        view.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        view.toolTip = "First page · Downloading full PDF…"
        show(view, expandable: false)
        showSpinner(in: view, centered: false)
    }

    func showMedia(_ view: NSView, file: URL? = nil, supportsImageZoom: Bool = false, remoteCopy: RemoteCopy? = nil) {
        show(view, expandable: true, file: file, supportsImageZoom: supportsImageZoom, remoteCopy: remoteCopy)
    }

    func clearMedia() {
        (media as? PreviewTextScrollView)?.stopVideo()
        (media as? CompactImageView)?.cancel()
        progress?.stopAnimation(nil)
        progress = nil
        (body.subviews.first { $0 is QLPreviewView } as? QLPreviewView)?.close()
        for view in body.subviews where view !== clickSurface { view.removeFromSuperview() }
        media = nil
        mediaFile = nil
        remoteCopy = nil
        imagePreview = nil
        supportsImageZoom = false
        updateControls()
    }

    @objc func toggleExpanded() {
        guard media != nil else { return }
        expanded.toggle()
        if !expanded { (media as? PreviewTextScrollView)?.markdownVideo?.playback?.pause() }
        resizeForMode()
        updateControls()
        updateImagePreview()
        if expanded {
            makeKeyAndOrderFront(nil)
            if let imagePreview { makeFirstResponder(imagePreview) }
        } else {
            resignKey()
        }
    }

    override func cancelOperation(_ sender: Any?) { close() }

    @objc private func closePreview() { close() }

    private func show(
        _ view: NSView, expandable: Bool, file: URL? = nil, supportsImageZoom: Bool = false, remoteCopy: RemoteCopy? = nil
    ) {
        clearMedia()
        if expandable { media = view }
        mediaFile = file
        self.remoteCopy = remoteCopy
        self.supportsImageZoom = supportsImageZoom
        body.addSubview(view, positioned: .below, relativeTo: clickSurface)
        fillBody(with: view)
        updateControls()
        updateImagePreview()
    }

    private func fillBody(with view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: body.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            view.topAnchor.constraint(equalTo: body.topAnchor),
            view.bottomAnchor.constraint(equalTo: body.bottomAnchor),
        ])
    }

    private func updateControls() {
        let action = expanded ? "Shrink preview" : "Expand preview"
        let symbol = expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        expandButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: action)
        expandButton.toolTip = action
        expandButton.isEnabled = media != nil
        downloadButton.isHidden = !expanded || (mediaFile == nil && remoteCopy == nil)
        clickSurface.isHidden = expanded || media == nil
        (media as? CodePreviewView)?.setExpanded(expanded)
        (media as? AVPlayerView)?.controlsStyle = remoteCopy?.isAudio == true ? .inline : (expanded ? .floating : .none)
    }

    private func updateImagePreview() {
        imagePreview?.removeFromSuperview()
        imagePreview = nil
        media?.isHidden = false
        guard expanded, supportsImageZoom, let mediaFile else { return }

        let image = RemotePreviewImageView(frame: .zero)
        imagePreview = image
        body.addSubview(image, positioned: .below, relativeTo: clickSurface)
        fillBody(with: image)
        media?.isHidden = true
        if let compact = media as? CompactImageView {
            compact.display(in: image)
            return
        }
        image.load(mediaFile) { [weak self, weak image] loaded in
            guard !loaded, let self, let image, self.imagePreview === image else { return }
            image.removeFromSuperview()
            self.imagePreview = nil
            self.media?.isHidden = false
        }
    }

    @objc private func saveMedia() {
        guard expanded, attachedSheet == nil else { return }
        if let remoteCopy {
            chooseCopyDestination(filename: remoteCopy.filename) { [weak self] destination in
                guard let destination else { return }
                Task {
                    do {
                        try await remoteCopy.save(destination)
                    } catch {
                        if let self, self.isVisible {
                            NSAlert(error: error).beginSheetModal(for: self, completionHandler: nil)
                        } else {
                            NSApp.presentError(error)
                        }
                    }
                }
            }
            return
        }
        guard let mediaFile else { return }
        let input: FileHandle
        do {
            // The open handle preserves the original bytes if another preview
            // replaces the temporary file while the save sheet is open.
            input = try FileHandle(forReadingFrom: mediaFile)
        } catch {
            NSAlert(error: error).beginSheetModal(for: self)
            return
        }

        chooseCopyDestination(filename: mediaFile.lastPathComponent) { [weak self] destination in
            guard let destination else {
                try? input.close()
                return
            }
            if destination.resolvingSymlinksInPath().standardizedFileURL ==
                mediaFile.resolvingSymlinksInPath().standardizedFileURL {
                try? input.close()
                if let self, self.isVisible {
                    let alert = NSAlert()
                    alert.messageText = "Choose a different location for the copy"
                    alert.informativeText = "The original file is already at the selected location."
                    alert.beginSheetModal(for: self)
                }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { try? input.close() }
                do {
                    try Self.saveCopy(from: input, to: destination)
                } catch {
                    DispatchQueue.main.async {
                        if let self, self.isVisible {
                            NSAlert(error: error).beginSheetModal(for: self)
                        } else {
                            NSApp.presentError(error)
                        }
                    }
                }
            }
        }
    }

    private func chooseCopyDestination(filename: String, completion: @escaping (URL?) -> Void) {
        let picker = NSSavePanel()
        picker.nameFieldStringValue = filename
        picker.canCreateDirectories = true
        picker.prompt = "Save"
        picker.beginSheetModal(for: self) { response in
            completion(response == .OK ? picker.url : nil)
        }
    }

    nonisolated static func saveCopy(from input: FileHandle, to destination: URL) throws {
        try saveCopy(to: destination) { copy in
            guard FileManager.default.createFile(atPath: copy.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            let output = try FileHandle(forWritingTo: copy)
            defer { try? output.close() }
            while let bytes = try input.read(upToCount: 256 * 1024), !bytes.isEmpty {
                try output.write(contentsOf: bytes)
            }
            try output.close()
        }
    }

    nonisolated static func saveCopy(to destination: URL, write: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let staging = try manager.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? manager.removeItem(at: staging) }
        let copy = staging.appendingPathComponent(destination.lastPathComponent)
        try write(copy)

        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: copy, options: .usingNewMetadataOnly)
        } else {
            try manager.moveItem(at: copy, to: destination)
        }
    }

    private func resizeForMode() {
        let bounds = availableFrame.insetBy(dx: 10, dy: 10)
        let preferred = expanded
            ? NSSize(width: min(1080, bounds.width * 0.85), height: min(760, bounds.height * 0.82))
            : Self.compactSize
        let size = NSSize(width: min(preferred.width, bounds.width), height: min(preferred.height, bounds.height))
        let gap: CGFloat = 16
        var x = anchor.x + gap
        var y = anchor.y - gap - size.height
        if x + size.width > bounds.maxX { x = anchor.x - gap - size.width }
        if y < bounds.minY { y = anchor.y + gap }
        let origin = NSPoint(x: min(max(x, bounds.minX), bounds.maxX - size.width),
                             y: min(max(y, bounds.minY), bounds.maxY - size.height))
        setFrame(NSRect(origin: origin, size: size), display: true)
    }

    /// Keep compact-media clicks separate from expanded playback controls.
    private final class ExpandSurface: NSView {
        var onClick: ((CGPoint) -> Void)?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) { onClick?(event.locationInWindow) }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    }
}
