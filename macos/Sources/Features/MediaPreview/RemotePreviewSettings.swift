import Combine
import Foundation

@MainActor
final class RemotePreviewSettings: ObservableObject {
    nonisolated static let automaticPreviewKey = "remotePreviewAutomatic"
    nonisolated static let defaultHostKey = "remotePreviewDefaultHost"
    nonisolated static let fileRulesKey = "filePreviewRenderers"

    @Published var automaticPreview: Bool {
        didSet { preferences.set(automaticPreview, forKey: Self.automaticPreviewKey) }
    }

    @Published private(set) var defaultHost: String?
    @Published private(set) var fileRules: FilePreviewRules

    private let preferences: UserDefaults

    init(preferences: UserDefaults = .ghostty) {
        self.preferences = preferences
        automaticPreview = preferences.object(forKey: Self.automaticPreviewKey) == nil ||
            preferences.bool(forKey: Self.automaticPreviewKey)
        defaultHost = preferences.string(forKey: Self.defaultHostKey).flatMap(SSHDestination.validated)
        fileRules = FilePreviewRules(stored: preferences.dictionary(forKey: Self.fileRulesKey) as? [String: String] ?? [:])
    }

    func addPreviewExtension(_ input: String) {
        var rules = fileRules
        rules.addExtension(input)
        saveFileRules(rules)
    }

    func setPreviewRenderer(_ renderer: FilePreviewRenderer, for ext: String) {
        var rules = fileRules
        rules.setRenderer(renderer, for: ext)
        saveFileRules(rules)
    }

    private func saveFileRules(_ rules: FilePreviewRules) {
        guard rules != fileRules else { return }
        fileRules = rules
        preferences.set(rules.stored, forKey: Self.fileRulesKey)
    }

    func saveDefaultHost(_ text: String) {
        let candidate = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.isEmpty {
            preferences.removeObject(forKey: Self.defaultHostKey)
            defaultHost = nil
        } else if let destination = SSHDestination.validated(candidate) {
            preferences.set(destination, forKey: Self.defaultHostKey)
            defaultHost = destination
        }
    }
}
