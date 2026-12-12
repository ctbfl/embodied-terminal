import SwiftUI

struct SettingsView: View {
    private struct ExtensionRow: Identifiable {
        let id: String
    }

    @ObservedObject var remotePreview: RemotePreviewSettings
    @State private var extensionDraft = ""

    private var extensionCandidate: String? { FilePreviewRules.normalizedExtension(extensionDraft) }
    private var canAddExtension: Bool {
        guard let extensionCandidate else { return false }
        return !remotePreview.fileRules.extensions.contains(extensionCandidate)
    }
    private var extensionRows: [ExtensionRow] {
        let filter = extensionDraft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let suffix = filter.hasPrefix(".") ? String(filter.dropFirst()) : filter
        return remotePreview.fileRules.extensions
            .filter { suffix.isEmpty || $0.contains(suffix) }
            .map { ExtensionRow(id: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            mediaSettings
            fileTypeSettings
        }
        .padding(20)
        .frame(width: 540, height: 580)
    }

    private var mediaSettings: some View {
        GroupBox("Media Preview") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Automatically preview copied file paths", isOn: $remotePreview.automaticPreview)
                Text("Preview copied local files and paths from the current terminal pane.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Automatically load web images in Markdown", isOn: $remotePreview.automaticallyLoadWebImages)
                Text("When enabled, opening a preview contacts the websites that host its images.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(6)
        }
    }

    private var fileTypeSettings: some View {
        GroupBox("File Types") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    TextField("Find or add an extension", text: $extensionDraft, prompt: Text("Find or add an extension, e.g. .py"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addExtension)
                    Button("Add Type", action: addExtension)
                        .disabled(!canAddExtension)
                }

                Table(extensionRows) {
                    TableColumn("Extension") { row in
                        Text(".\(row.id)")
                            .font(.system(.body, design: .monospaced))
                    }
                    .width(min: 90, ideal: 120)
                    TableColumn("Preview") { row in
                        Picker("Preview for .\(row.id)", selection: rendererBinding(for: row.id)) {
                            ForEach(remotePreview.fileRules.renderers(for: row.id), id: \.self) { renderer in
                                Text(renderer.title).tag(renderer)
                            }
                        }
                        .labelsHidden()
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .padding(6)
        }
    }

    private func addExtension() {
        guard canAddExtension, let extensionCandidate else { return }
        remotePreview.addPreviewExtension(extensionCandidate)
        extensionDraft = ".\(extensionCandidate)"
    }

    private func rendererBinding(for ext: String) -> Binding<FilePreviewRenderer> {
        Binding {
            remotePreview.fileRules.renderer(for: ext)
        } set: { renderer in
            remotePreview.setPreviewRenderer(renderer, for: ext)
        }
    }
}

struct SettingsView_Previews: PreviewProvider {
    @MainActor
    static var previews: some View {
        SettingsView(remotePreview: RemotePreviewSettings())
    }
}
