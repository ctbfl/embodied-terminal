import SwiftUI

struct SettingsView: View {
    @ObservedObject var remotePreview: RemotePreviewSettings
    @State private var hostDraft = ""

    private var hostCandidate: String { hostDraft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hostIsValid: Bool {
        hostCandidate.isEmpty || SSHDestination.validated(hostCandidate) != nil
    }

    var body: some View {
        Form {
            Section("Media Preview") {
                Toggle("Automatically preview copied media paths", isOn: $remotePreview.automaticPreview)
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
        }
        .formStyle(.grouped)
        .padding()
        .frame(width: 510, height: 276)
        .onAppear { hostDraft = remotePreview.defaultHost ?? "" }
    }

    private func saveHost() {
        guard hostIsValid else { return }
        remotePreview.saveDefaultHost(hostCandidate)
        hostDraft = remotePreview.defaultHost ?? ""
    }
}

struct SettingsView_Previews: PreviewProvider {
    @MainActor
    static var previews: some View {
        SettingsView(remotePreview: RemotePreviewSettings())
    }
}
