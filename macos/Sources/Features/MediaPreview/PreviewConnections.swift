import Foundation

/// Only successful, fully closed preview reads are eligible for reuse. Streams
/// own their own transfer until playback stops. Uploads never enter this pool.
@MainActor
enum PreviewConnections {
    private struct Idle {
        let transfer: SSHFileTransfer
        let expiry: Task<Void, Never>
    }

    private static var slots: [SSHFileTransfer.Source: Idle] = [:]

    static func take(_ source: SSHFileTransfer.Source) -> SSHFileTransfer {
        if let idle = slots.removeValue(forKey: source) {
            idle.expiry.cancel()
            if idle.transfer.isRunning { return idle.transfer }
            idle.transfer.cancel()
        }
        return SSHFileTransfer(source: source)
    }

    static func release(_ transfer: SSHFileTransfer, for source: SSHFileTransfer.Source) {
        guard transfer.isRunning else { transfer.cancel(); return }
        discard(source)
        if slots.count >= 2, let other = slots.keys.first { discard(other) }
        let expiry = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { discard(source) }
        }
        slots[source] = Idle(transfer: transfer, expiry: expiry)
    }

    static func discard(_ source: SSHFileTransfer.Source) {
        guard let idle = slots.removeValue(forKey: source) else { return }
        idle.expiry.cancel()
        idle.transfer.cancel()
    }
}
