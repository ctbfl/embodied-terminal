import SwiftUI

private struct SSHPaneTitleDrop: DropDelegate {
    let upload: SSHPaneUpload

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [.fileURL]) && upload.activeTarget != nil
    }

    func dropEntered(info: DropInfo) {
        upload.beginDrag(hasFiles: true)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        upload.updateDrag()
        return DropProposal(operation: upload.targetForDrop == nil ? .cancel : .copy)
    }

    func dropExited(info: DropInfo) {
        upload.endDrag()
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { upload.endDrag() }
        guard let target = upload.targetForDrop else { return false }
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { return false }

        Task { @MainActor [weak upload] in
            var files: [URL] = []
            for provider in providers {
                let file: URL? = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: NSURL.self) { item, _ in
                        continuation.resume(returning: item as? URL)
                    }
                }
                guard let file, file.isFileURL else { return }
                files.append(file)
            }
            upload?.presentFiles(files, target: target)
        }
        return true
    }
}

struct SSHPaneTitleBar: View {
    @ObservedObject var surfaceView: Ghostty.SurfaceView
    @ObservedObject var sshSession: PaneSSHSession
    let backgroundColor: Color
    let unfocusedShade: Color?
    let dividerColor: Color
    @State private var draft = ""
    @FocusState private var editing: Bool

    var body: some View {
        let machine = sshSession.machine ?? "local"
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Circle()
                    .frame(width: 4, height: 4)
                    .accessibilityHidden(true)
                Text(machine)
                    .font(.caption.monospaced().weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .foregroundStyle(Color(nsColor: .linkColor))
            .help("Current machine: \(machine)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Current machine: \(machine)")
            .layoutPriority(1)

            Text("·")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            titleField
                .frame(minWidth: 36)
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background {
            backgroundColor
                .overlay {
                    if let unfocusedShade { unfocusedShade }
                }
        }
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(dividerColor)
                .frame(height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onDrop(of: [.fileURL], delegate: SSHPaneTitleDrop(upload: surfaceView.sshUpload))
    }

    private var titleField: some View {
        TextField("Add title", text: $draft)
            .textFieldStyle(.plain)
            .font(.caption.weight(.medium))
            .multilineTextAlignment(.leading)
            .focused($editing)
            .accessibilityLabel("Pane title")
            .help("Press Return or click away to save the pane title.")
            .onAppear { draft = surfaceView.paneLabel ?? "" }
            .onChange(of: surfaceView.paneLabel) { title in
                if !editing { draft = title ?? "" }
            }
            .onChange(of: editing) { focused in
                guard !focused else { return }
                // A closed pane must not regain its title through Undo.
                if let window = surfaceView.window, window.isVisible,
                   let controller = window.windowController as? BaseTerminalController,
                   controller.surfaceTree.contains(surfaceView) {
                    saveDraft()
                } else {
                    draft = surfaceView.paneLabel ?? ""
                }
            }
            .onSubmit {
                saveDraft()
                finishEditing()
            }
            .onExitCommand {
                guard editing else { return }
                draft = surfaceView.paneLabel ?? ""
                finishEditing()
            }
    }

    private func saveDraft() {
        let title = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = title.isEmpty ? nil : title
        if surfaceView.paneLabel != label { surfaceView.paneLabel = label }
        draft = title
    }

    private func finishEditing() {
        editing = false
        Ghostty.moveFocus(to: surfaceView)
    }
}

struct SSHUploadDropOverlay: View {
    @ObservedObject var upload: SSHPaneUpload

    var body: some View {
        if let destination = upload.dropDestination {
            Rectangle()
                .fill(Color.accentColor.opacity(0.12))
                .overlay { Rectangle().strokeBorder(Color.accentColor, lineWidth: 2) }
                .overlay(alignment: .top) {
                    Text("Drop to upload to \(destination)")
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                        .padding(8)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
