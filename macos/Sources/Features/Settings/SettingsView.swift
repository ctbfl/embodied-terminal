import SwiftUI

struct SettingsView: View {
    private struct ExtensionRow: Identifiable {
        let id: String
    }

    @ObservedObject var remotePreview: RemotePreviewSettings
    @State private var hostDraft = ""
    @State private var extensionDraft = ""

    private var hostCandidate: String { hostDraft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hostIsValid: Bool {
        hostCandidate.isEmpty || SSHDestination.validated(hostCandidate) != nil
    }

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
        Form {
            Section("Media Preview") {
                Toggle("Automatically preview copied file paths", isOn: $remotePreview.automaticPreview)
                Text("Preview copied local files and paths from the current terminal pane.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LabeledContent("Default SSH server") {
                    HStack {
                        TextField("Default SSH server", text: $hostDraft, prompt: Text("SSH alias or user@host"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(saveHost)
                        Button("Save", action: saveHost)
                            .disabled(!hostIsValid || hostCandidate == (remotePreview.defaultHost ?? ""))
                    }
                }
                if hostIsValid {
                    Text("Used for missing absolute paths when no SSH pane is active.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Enter an SSH alias, hostname, IPv4 address, or user@host.")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Section("File Types") {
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
                .frame(height: 230)
            }
        }
        .formStyle(.grouped)
        .padding()
        .frame(width: 540, height: 580)
        .onAppear { hostDraft = remotePreview.defaultHost ?? "" }
    }

    private func saveHost() {
        guard hostIsValid else { return }
        remotePreview.saveDefaultHost(hostCandidate)
        hostDraft = remotePreview.defaultHost ?? ""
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
