import Combine
import Foundation

@MainActor
final class RemotePreviewSettings: ObservableObject {
    nonisolated static let automaticPreviewKey = "remotePreviewAutomatic"
    nonisolated static let defaultHostKey = "remotePreviewDefaultHost"

    @Published var automaticPreview: Bool {
        didSet { preferences.set(automaticPreview, forKey: Self.automaticPreviewKey) }
    }

    @Published private(set) var defaultHost: String?

    private let preferences: UserDefaults

    init(preferences: UserDefaults = .ghostty) {
        self.preferences = preferences
        automaticPreview = preferences.object(forKey: Self.automaticPreviewKey) == nil ||
            preferences.bool(forKey: Self.automaticPreviewKey)
        defaultHost = preferences.string(forKey: Self.defaultHostKey).flatMap(SSHDestination.validated)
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
