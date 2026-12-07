import AppKit
import SwiftUI

@MainActor
final class SSHUploadSheet: ObservableObject {
    let target: PaneSSHSession.UploadTarget
    let files: [URL]
    @Published var directory: String {
        didSet {
            if oldValue != directory {
                suggestions = []
                directoryWasEdited = true
            }
        }
    }
    @Published private(set) var directoryHint: String
    @Published private(set) var suggestions: [String] = []
    @Published private(set) var selectedSuggestion = 0
    @Published private(set) var message = ""
    @Published private(set) var busy = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var uploaded: [String] = []
    private weak var session: PaneSSHSession?
    private var transfer: SSHFileTransfer
    private var task: Task<Void, Never>?
    private var lookup: Task<Void, Never>?
    private var prefill: Task<Void, Never>?
    private var referenceDirectory: String?
    private var directoryWasEdited = false
    private var suggestionParent = ""
    private var completed: Set<URL> = []

    private init(files: [URL], target: PaneSSHSession.UploadTarget, session: PaneSSHSession) {
        self.files = files
        self.target = target
        self.session = session
        self.directory = target.lastDirectory ?? ""
        self.referenceDirectory = target.lastDirectory
        self.directoryHint = target.lastDirectory == nil
            ? "Remote shell directory unavailable" : "Last confirmed remote directory"
        self.transfer = SSHFileTransfer(source: target.source)
    }

    static func show(
        files: [URL], target: PaneSSHSession.UploadTarget, session: PaneSSHSession, window: NSWindow
    ) {
        guard window.attachedSheet == nil,
              let current = session.uploadTarget, current.sessionID == target.sessionID else { return }
        let model = SSHUploadSheet(files: files, target: current, session: session)
        let panel = NSPanel()
        panel.contentViewController = NSHostingController(
            rootView: SSHUploadView(model: model) { [weak window, weak panel] in
                if let window, let panel { window.endSheet(panel) }
            })
        window.beginSheet(panel) { _ in model.stop() }
        model.prefillDirectory()
    }

    var isComplete: Bool { completed.count == files.count }

    func stop() {
        task?.cancel()
        lookup?.cancel()
        prefill?.cancel()
        transfer.cancel()
    }

    func cancelUpload() {
        task?.cancel()
        transfer.cancel()
    }

    private func resetConnection() {
        transfer.cancel()
        transfer = SSHFileTransfer(source: target.source)
    }

    private func checkSession() throws {
        guard session?.uploadTarget?.sessionID == target.sessionID else {
            throw UploadError.sessionChanged
        }
    }

    private func prefillDirectory() {
        let pid = target.shellPID
        directoryHint = "Checking the current SSH directory…"
        let transfer = self.transfer
        prefill = Task {
            defer { prefill = nil }
            do {
                let path = try await transfer.perform { client in try client.shellDirectory(pid: pid) }
                try Task.checkCancellation()
                try checkSession()
                session?.rememberDirectory(path, sessionID: target.sessionID)
                referenceDirectory = path
                if !directoryWasEdited, !busy {
                    directory = path
                    directoryHint = "Current SSH directory"
                } else {
                    directoryHint = "Custom destination"
                }
            } catch is CancellationError {
                return
            } catch {
                directoryHint = referenceDirectory == nil
                    ? "Remote shell directory unavailable" : "Last confirmed remote directory"
            }
        }
    }

    func completeDirectory() {
        guard !busy, lookup == nil else { return }
        let entered = directory
        let query = entered.isEmpty ? "~/" : entered
        let parent: String
        let prefix: String
        if let slash = query.lastIndex(of: "/") {
            parent = String(query[...slash])
            prefix = String(query[query.index(after: slash)...])
        } else {
            parent = ""
            prefix = query
        }
        let base = referenceDirectory
        let transfer = self.transfer
        lookup = Task {
            defer { lookup = nil }
            do {
                try checkSession()
                let candidates = try await transfer.perform { client in
                    let resolved = try Self.absoluteDirectory(parent.isEmpty ? "." : parent, base: base, client: client)
                    return try client.directories(in: resolved, matching: prefix)
                }
                try Task.checkCancellation()
                try checkSession()
                guard entered == directory else { return }
                message = candidates.isEmpty ? "No matching remote folders." : ""
                if candidates.count == 1, let first = candidates.first {
                    directory = parent + first + "/"
                } else {
                    suggestionParent = parent
                    selectedSuggestion = 0
                    suggestions = candidates
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
                resetConnection()
            }
        }
    }

    func chooseSuggestion(_ name: String) {
        directory = suggestionParent + name + "/"
        suggestions = []
    }

    func moveSuggestion(by step: Int) {
        selectedSuggestion = min(max(selectedSuggestion + step, 0), suggestions.count - 1)
    }

    func dismissSuggestions() {
        suggestions = []
    }

    func upload() {
        guard !busy, !isComplete, !directory.isEmpty else { return }
        let path = directory
        let base = referenceDirectory
        let transfer = self.transfer
        let remaining = files.filter { !completed.contains($0) }
        lookup?.cancel()
        suggestions = []
        busy = true
        task = Task { [self] in
            defer {
                busy = false
                task = nil
            }
            do {
                message = "Checking the remote directory…"
                try checkSession()
                let resolved = try await transfer.perform { client in
                    let resolved = try Self.absoluteDirectory(path, base: base, client: client)
                    try client.checkDirectory(resolved)
                    return resolved
                }
                for file in remaining {
                    try Task.checkCancellation()
                    try checkSession()
                    let size = Double((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    message = "Uploading \(file.lastPathComponent)…"
                    progress = 0
                    let remotePath = try await transfer.perform { [weak self] client in
                        var lastUpdate: UInt64 = 0
                        return try client.upload(file, to: resolved, checkCancellation: transfer.checkCancellation) { bytes in
                            guard size > 0, bytes >= lastUpdate + 256 * 1024 else { return }
                            lastUpdate = bytes
                            let fraction = min(Double(bytes) / size, 1)
                            DispatchQueue.main.async { self?.progress = fraction }
                        }
                    }
                    completed.insert(file)
                    uploaded.append(remotePath)
                }
                message = "Uploaded \(uploaded.count) of \(files.count) files."
            } catch is CancellationError {
                message = "Upload cancelled. \(uploaded.count) of \(files.count) files uploaded."
                resetConnection()
            } catch {
                message = error.localizedDescription
                resetConnection()
            }
        }
    }

    nonisolated private static func absoluteDirectory(_ path: String, base: String?, client: SFTPClient) throws -> String {
        let expanded: String
        if path == "~" || path.hasPrefix("~/") {
            let home = try client.realPath(".")
            expanded = path == "~" ? home : home + "/" + path.dropFirst(2)
        } else if path.hasPrefix("/") {
            expanded = path
        } else if let base {
            expanded = base + "/" + path
        } else {
            throw UploadError.absolutePathRequired
        }
        guard expanded.utf8.count <= 4096, expanded.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SFTPClient.Failure.invalidPath
        }
        return try client.realPath(expanded)
    }

    private enum UploadError: LocalizedError {
        case sessionChanged, absolutePathRequired

        var errorDescription: String? {
            switch self {
            case .sessionChanged: "The SSH session changed. Close this sheet and open Upload Files again."
            case .absolutePathRequired: "Use an absolute remote path or start with ~/."
            }
        }
    }
}

private struct SSHUploadView: View {
    @ObservedObject var model: SSHUploadSheet
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Upload to \(model.target.source.displayName)").font(.headline)
                Text(model.files.map(\.lastPathComponent).joined(separator: ", "))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !model.isComplete {
                Text("Remote directory").font(.subheadline)
                HStack {
                    SSHUploadPathField(text: $model.directory, model: model)
                        .frame(height: 23)
                    Button("Home") { model.directory = "~/" }
                }
                HStack {
                    Text(model.directoryHint)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Complete Path", action: model.completeDirectory)
                }
                .font(.caption)
                if !model.suggestions.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(model.suggestions.enumerated()), id: \.offset) { index, name in
                                    Button {
                                        model.chooseSuggestion(name)
                                    } label: {
                                        Text(name + "/")
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 3)
                                            .background(index == model.selectedSuggestion
                                                        ? Color.accentColor.opacity(0.2) : Color.clear)
                                    }
                                    .buttonStyle(.plain)
                                    .id(index)
                                }
                            }
                        }
                        .frame(height: min(132, CGFloat(model.suggestions.count) * 24))
                        .onChange(of: model.selectedSuggestion) { proxy.scrollTo($0) }
                    }
                }
            }
            if model.busy {
                ProgressView(value: model.progress)
            }
            if !model.message.isEmpty {
                Text(model.message)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if !model.uploaded.isEmpty {
                Text(model.uploaded.joined(separator: "\n"))
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
            HStack {
                if !model.uploaded.isEmpty {
                    Button("Copy Remote Paths") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(model.uploaded.joined(separator: "\n"), forType: .string)
                    }
                }
                Spacer()
                Button(model.busy ? "Stop Upload" : model.isComplete ? "Done" : "Cancel") {
                    if model.busy {
                        model.cancelUpload()
                    } else {
                        close()
                    }
                }
                .keyboardShortcut(.cancelAction)
                if !model.isComplete {
                    Button(model.uploaded.isEmpty ? "Upload" : "Retry Remaining", action: model.upload)
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.busy || model.directory.isEmpty)
                }
            }
        }
        .padding(20)
        .frame(width: 490)
    }
}

private struct SSHUploadPathField: NSViewRepresentable {
    @Binding var text: String
    let model: SSHUploadSheet

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.placeholderString = "/path/to/folder"
        field.setAccessibilityLabel("Remote directory")
        field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        field.isEditable = !model.busy
        if field.stringValue != text { field.stringValue = text }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SSHUploadPathField
        init(parent: SSHUploadPathField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let model = parent.model
            if selector == #selector(NSResponder.insertTab(_:)) {
                model.completeDirectory()
                return true
            }
            guard !model.suggestions.isEmpty else { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): model.moveSuggestion(by: -1)
            case #selector(NSResponder.moveDown(_:)): model.moveSuggestion(by: 1)
            case #selector(NSResponder.insertNewline(_:)):
                model.chooseSuggestion(model.suggestions[model.selectedSuggestion])
            case #selector(NSResponder.cancelOperation(_:)): model.dismissSuggestions()
            default: return false
            }
            return true
        }
    }
}
