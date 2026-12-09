import Combine
import Darwin
import Foundation

/// Tracks SSH launched by Ghostty's local shell wrapper for one pane.
@MainActor
final class PaneSSHSession: ObservableObject {
    @Published private(set) var machine: String?
    private var reportedDirectory: (sessionID: String, path: String)?
    private var shellReportedDirectory: (sessionID: String, path: String)?
    private var reportedShellPID: (sessionID: String, pid: UInt32)?

    struct UploadTarget: Sendable {
        let sessionID: String
        let destination: String
        let lastDirectory: String?
        let lastShellDirectory: String?
        let shellPID: UInt32
        let route: SSHFileTransfer.Route

        var source: SSHFileTransfer.Source { .init(alias: destination, route: route, shellPID: shellPID) }
    }

    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ghostty-ssh-\(UUID().uuidString)", isDirectory: true)
    private var directoryWatcher: DispatchSourceFileSystemObject?
    private var foregroundCheck: Task<Void, Never>?

    init() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return
        }

        let descriptor = open(directory.path, O_EVTONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        let watcher = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: .main)
        watcher.setEventHandler { [weak self] in self?.refresh() }
        watcher.setCancelHandler { _ = close(descriptor) }
        directoryWatcher = watcher
        watcher.resume()
    }

    deinit {
        directoryWatcher?.cancel()
        foregroundCheck?.cancel()
        try? FileManager.default.removeItem(at: directory)
    }

    var hasForegroundSession: Bool { scan().foreground != nil }

    var uploadTarget: UploadTarget? {
        guard let session = scan().foreground, let destination = session.previewDestination,
              let route = session.route, let report = reportedShellPID, report.sessionID == session.id else { return nil }
        return UploadTarget(
            sessionID: session.id, destination: destination,
            lastDirectory: reportedDirectory?.sessionID == session.id ? reportedDirectory?.path : nil,
            lastShellDirectory: shellReportedDirectory?.sessionID == session.id ? shellReportedDirectory?.path : nil,
            shellPID: report.pid,
            route: route)
    }

    func reportDirectory(_ report: String) {
        guard let session = scan().foreground else { return }
        if let path = Self.directory(from: report, sessionID: session.id) {
            reportedDirectory = (session.id, path)
            shellReportedDirectory = (session.id, path)
        } else if session.route != nil, let pid = Self.shellPID(from: report, sessionID: session.id) {
            reportedShellPID = (session.id, pid)
        }
    }

    func rememberDirectory(_ path: String, sessionID: String) {
        guard scan().foreground?.id == sessionID else { return }
        reportedDirectory = (sessionID, path)
    }

    nonisolated static func shellPID(from report: String, sessionID: String) -> UInt32? {
        let prefix = sessionID + "@"
        guard report.hasPrefix(prefix) else { return nil }
        let number = report.dropFirst(prefix.count)
        guard number.utf8.allSatisfy({ (48...57).contains($0) }),
              let pid = UInt32(number), pid > 1 else { return nil }
        return pid
    }

    nonisolated static func directory(from report: String, sessionID: String) -> String? {
        guard report.hasPrefix(sessionID) else { return nil }
        let path = String(report.dropFirst(sessionID.count))
        guard path.hasPrefix("/"), path.utf8.count <= 4096,
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return path
    }

    private func refresh() {
        let current = scan()
        if machine != current.foreground?.machine { machine = current.foreground?.machine }
        if !current.hasLiveProcess {
            reportedDirectory = nil
            shellReportedDirectory = nil
            reportedShellPID = nil
        }

        // While an SSH wrapper is live, also detect foreground job changes and
        // exits that cannot remove their registration. Local panes stay idle.
        if current.hasLiveProcess {
            guard foregroundCheck == nil else { return }
            foregroundCheck = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    self.refresh()
                }
            }
        } else {
            foregroundCheck?.cancel()
            foregroundCheck = nil
        }
    }

    private struct Registration {
        let machine: String
        let previewDestination: String?
        let id: String
        let route: SSHFileTransfer.Route?

        init?(contents: String) {
            let fields = contents.split(separator: "\n", omittingEmptySubsequences: false)
            guard (3...4).contains(fields.count), let host = fields.first,
                  host.utf8.count <= 253,
                  host.range(of: #"\A[A-Za-z0-9:][A-Za-z0-9:._%\-]*\z"#, options: .regularExpression) != nil,
                  fields[2].count == 32,
                  fields[2].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { return nil }
            machine = String(host)
            previewDestination = SSHDestination.validated(String(fields[1]))
            id = String(fields[2])
            if fields.count == 4 {
                let target = SSHDestination.validated(String(fields[3]))
                guard fields[3].isEmpty || target != nil else { return nil }
                route = .init(socket: "/tmp/embodied-ssh-\(id)/s", relayTarget: target)
            } else {
                route = nil
            }
        }
    }

    private nonisolated func scan() -> (foreground: Registration?, hasLiveProcess: Bool) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        var hasLiveProcess = false
        let foreground = files.compactMap { file -> Registration? in
            guard let pid = pid_t(file.lastPathComponent), pid > 0 else { return nil }
            var process = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &process, size) == size,
                  process.pbi_uid == geteuid(), process.pbi_pgid > 0,
                  let creation = try? file.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  creation.timeIntervalSince1970 >= Double(process.pbi_start_tvsec) else { return nil }
            hasLiveProcess = true
            guard process.pbi_pgid == process.e_tpgid,
                  let contents = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            return Registration(contents: contents)
        }
        return (foreground.count == 1 ? foreground.first : nil, hasLiveProcess)
    }
}
