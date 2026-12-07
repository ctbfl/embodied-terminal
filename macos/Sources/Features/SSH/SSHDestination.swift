import Foundation

enum SSHDestination {
    /// Validates a hostname or alias, optionally prefixed with an SSH username.
    static func validated(_ text: String) -> String? {
        let destination = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard destination.utf8.count <= 253,
              destination.range(of: #"\A[A-Za-z0-9][A-Za-z0-9._-]*(?:@[A-Za-z0-9][A-Za-z0-9._-]*)?\z"#,
                                options: .regularExpression) != nil else { return nil }
        return destination
    }
}
