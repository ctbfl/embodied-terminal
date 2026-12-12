import Darwin
import Foundation

/// Serializes directory lookups and file transfers on one SFTP subsystem.
final class SSHFileTransfer: @unchecked Sendable {
    struct Route: Hashable, Sendable {
        let socket: String
        let relayTarget: String?
    }

    struct Source: Hashable, Sendable {
        let alias: String
        let route: Route
        let shellPID: UInt32

        var displayName: String { route.relayTarget ?? alias }
    }

    private let source: Source
    private let queue = DispatchQueue(label: "dev.embodied.terminal.sftp", qos: .userInitiated)
    private var client: SFTPClient?
    private let stateLock = NSLock()
    private var process: Process?
    private var cancelled = false

    init(source: Source) {
        self.source = source
    }

    var isRunning: Bool {
        stateLock.withLock { !cancelled && process?.isRunning == true }
    }

    func cancel() {
        let running = stateLock.withLock { () -> Process? in
            guard !cancelled else { return nil }
            cancelled = true
            return process
        }
        // Interrupt the pipe read even when the transfer queue is blocked on a reply.
        if let running, running.isRunning { running.terminate() }
    }

    func checkCancellation() throws {
        if stateLock.withLock({ cancelled }) { throw CancellationError() }
    }

    enum Access {
        case checkRemoteShell
        // The focused pane's pinned route determines where copied paths are read.
        case clipboardPreview
        // A video handle is only valid on the subsystem that opened it.
        case existingHandle
    }

    func perform<Value: Sendable>(
        access: Access = .checkRemoteShell,
        _ operation: @escaping @Sendable (SFTPClient) throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    try self.checkCancellation()
                    if self.client == nil {
                        guard access != .existingHandle else { throw SFTPClient.Failure.connection }
                        self.client = try self.connect()
                    }
                    guard let client = self.client else { throw SFTPClient.Failure.connection }
                    if access == .checkRemoteShell {
                        try client.checkForegroundShell(pid: self.source.shellPID)
                    }
                    continuation.resume(returning: try operation(client))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func connect() throws -> SFTPClient {
        let input = Pipe()
        let output = Pipe()
        let diagnostics = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = Self.arguments(for: source)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        try stateLock.withLock {
            guard !cancelled else { throw CancellationError() }
            try process.run()
            self.process = process
        }
        do {
            return try SFTPClient(
                input: input.fileHandleForWriting, output: output.fileHandleForReading,
                diagnostics: diagnostics.fileHandleForReading)
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    static func arguments(for source: Source) -> [String] {
        let options = [
            "-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ClearAllForwardings=yes",
            "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
        ]
        let route = source.route
        // Prevent OpenSSH's normal fallback to a new connection if a socket
        // disappears. The path and PID would belong to the previous backend.
        let reuse = ["-F", "/dev/null", "-S", route.socket, "-o", "ControlMaster=no", "-o", "ProxyCommand=false"]
        if let target = route.relayTarget {
            // Both the socket and host are validated local registration data.
            let inner = ["exec", "ssh"] + options + reuse + ["-s", "--", target, "sftp"]
            return options + reuse + ["--", source.alias, inner.joined(separator: " ")]
        }
        return options + reuse + ["-s", "--", source.alias, "sftp"]
    }
}

/// SFTP v3 over the system OpenSSH client. Paths are protocol strings, including
/// names with quotes, whitespace, or shell glob characters.
final class SFTPClient {
    struct ReadableFile: Sendable {
        fileprivate let handle: Data
        let size: Int64
        let modified: UInt32?
    }

    private struct Attributes {
        let size: UInt64?
        let mode: UInt32
        let modified: UInt32?
    }

    static let rangeSize = 512 * 1024

    enum Failure: LocalizedError {
        case connection, timedOut, invalidResponse, invalidPath, listingTooLarge, unconfirmedDestination, fileTooLarge
        case unreadableVideo, incompleteFile
        case status(UInt32, String)
        case ssh(String)

        var errorDescription: String? {
            switch self {
            case .connection: "The SFTP connection closed. Check the SSH session and try again."
            case .timedOut: "The remote server did not respond in time."
            case .invalidResponse: "The remote server returned an invalid SFTP response."
            case .invalidPath: "Enter an existing remote directory or select a regular local file."
            case .listingTooLarge: "This directory has too many entries to complete. Enter the path directly."
            case .unconfirmedDestination: "The final SSH destination could not be confirmed."
            case .fileTooLarge: "This file is too large to preview."
            case .unreadableVideo: "The remote video is empty or its size could not be determined."
            case .incompleteFile: "The remote file changed or ended unexpectedly."
            case let .status(code, detail): "SFTP error \(code): \(detail)"
            case let .ssh(detail): detail
            }
        }
    }

    private enum Message: UInt8 {
        case initialize = 1, version, open, close, read, write, lstat, fstat, openDirectory = 11, readDirectory
        case remove, realpath = 16, stat, rename, readlink
        case status = 101, handle, data, names, attributes
    }

    private struct Packet {
        var data: Data
        var offset = 0

        init(_ data: Data = Data()) { self.data = data }

        mutating func put(_ value: UInt32) {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }

        mutating func put(_ value: UInt64) {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }

        mutating func put(_ value: Data) {
            put(UInt32(value.count))
            data.append(value)
        }

        mutating func put(_ value: String) { put(Data(value.utf8)) }

        mutating func getInt() throws -> UInt32 {
            try take(4).reduce(0) { ($0 << 8) | UInt32($1) }
        }

        mutating func getBytes() throws -> Data { try take(Int(getInt())) }

        mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, count <= data.count - offset else { throw Failure.invalidResponse }
            defer { offset += count }
            return data.subdata(in: offset..<(offset + count))
        }

        mutating func attributes() throws -> Attributes {
            let flags = try getInt()
            let size = flags & 1 != 0 ? try take(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } : nil
            if flags & 2 != 0 { _ = try take(8) }
            let mode = flags & 4 != 0 ? try getInt() : 0
            var modified: UInt32?
            if flags & 8 != 0 {
                _ = try getInt() // atime
                modified = try getInt()
            }
            if flags & 0x80000000 != 0 {
                let count = try getInt()
                guard count <= 4096 else { throw Failure.invalidResponse }
                for _ in 0..<count {
                    _ = try getBytes()
                    _ = try getBytes()
                }
            }
            return Attributes(size: size, mode: mode, modified: modified)
        }
    }

    private let input: FileHandle
    private let output: FileHandle
    private let diagnostics: FileHandle
    private var sequence: UInt32 = 0

    init(input: FileHandle, output: FileHandle, diagnostics: FileHandle) throws {
        self.input = input
        self.output = output
        self.diagnostics = diagnostics
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        var version = Packet()
        version.put(UInt32(3))
        try send(.initialize, payload: version)
        let (type, response) = try receive()
        var packet = response
        guard type == .version, try packet.getInt() == 3 else { throw Failure.invalidResponse }
    }

    func realPath(_ path: String) throws -> String {
        try namedPath(.realpath, path: path)
    }

    func shellDirectory(pid: UInt32) throws -> String {
        let path = try namedPath(.readlink, path: "/proc/\(pid)/cwd")
        guard path.utf8.count <= 4096, path.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Failure.invalidPath
        }
        try checkDirectory(path)
        return path
    }

    private func namedPath(_ type: Message, path: String) throws -> String {
        var reply = try pathRequest(type, path: path, expecting: .names)
        guard try reply.getInt() > 0,
              let resolved = String(data: try reply.getBytes(), encoding: .utf8),
              resolved.hasPrefix("/") else { throw Failure.invalidPath }
        return resolved
    }

    func checkDirectory(_ path: String) throws {
        var reply = try pathRequest(.stat, path: path, expecting: .attributes)
        guard try reply.attributes().mode & 0o170000 == 0o040000 else { throw Failure.invalidPath }
    }

    func openRegularFile(_ path: String) throws -> ReadableFile {
        // Check before OPEN so a named pipe or device isn't opened as a video or document.
        var reply = try pathRequest(.stat, path: path, expecting: .attributes)
        guard try reply.attributes().mode & 0o170000 == 0o100000 else { throw Failure.invalidPath }
        return try openReadableFile(path)
    }

    func openClipboardPreviewFile(_ selection: String, shellPID: UInt32, lastShellDirectory: String?)
        throws -> (path: String, file: ReadableFile) {
        let joined: String
        if selection.hasPrefix("/") {
            joined = selection
        } else {
            if selection.hasPrefix("~/") {
                joined = try realPath(".") + "/" + selection.dropFirst(2)
            } else {
                joined = try previewShellDirectory(pid: shellPID, fallback: lastShellDirectory) + "/" + selection
            }
        }
        guard joined.utf8.count <= 4096 else { throw Failure.invalidPath }
        let path = try realPath(joined)
        guard path.utf8.count <= 4096, path.rangeOfCharacter(from: .controlCharacters) == nil else { throw Failure.invalidPath }
        return (path, try openRegularFile(path))
    }

    private func openForReading(_ path: String) throws -> Data {
        var openRequest = Packet()
        openRequest.put(path)
        openRequest.put(UInt32(1)) // READ
        openRequest.put(UInt32(0))
        var opened = try exchange(.open, payload: openRequest, expecting: .handle)
        return try opened.getBytes()
    }

    private func read(handle: Data, offset: UInt64, length: UInt32) throws -> Data? {
        let request = Self.readRequest(handle: handle, offset: offset, length: length)
        do {
            let reply = try exchange(.read, payload: request, expecting: .data)
            return try Self.readBytes(reply, length: length)
        } catch Failure.status(1, _) {
            return nil
        }
    }

    private static func readRequest(handle: Data, offset: UInt64, length: UInt32) -> Packet {
        var request = Packet()
        request.put(handle)
        request.put(offset)
        request.put(length)
        return request
    }

    private static func readBytes(_ packet: Packet, length: UInt32) throws -> Data {
        var packet = packet
        let bytes = try packet.getBytes()
        guard !bytes.isEmpty, bytes.count <= length else { throw Failure.invalidResponse }
        return bytes
    }

    func openReadableFile(_ path: String) throws -> ReadableFile {
        let handle = try openForReading(path)
        do {
            var request = Packet()
            request.put(handle)
            var reply = try exchange(.fstat, payload: request, expecting: .attributes)
            let attributes = try reply.attributes()
            let kind = attributes.mode & 0o170000
            guard kind == 0 || kind == 0o100000, let size = attributes.size, let length = Int64(exactly: size), length > 0 else {
                throw Failure.unreadableVideo
            }
            return ReadableFile(handle: handle, size: length, modified: attributes.modified)
        } catch {
            try? close(handle)
            throw error
        }
    }

    func close(_ file: ReadableFile) throws { try close(file.handle) }

    /// Pipeline ordinary SFTP v3 reads so a byte range doesn't require one round trip per 32 KiB.
    func readRange(_ file: ReadableFile, offset: Int64, length: Int) throws -> Data {
        guard offset >= 0, offset < file.size, (1...Self.rangeSize).contains(length),
              length <= file.size - offset else { throw Failure.invalidResponse }
        let packetSize = 32 * 1024
        var pending: [UInt32: Int] = [:]
        var blocks = Array(repeating: Data(), count: (length + packetSize - 1) / packetSize)
        for index in blocks.indices {
            let start = index * packetSize
            let count = UInt32(min(packetSize, length - start))
            let payload = Self.readRequest(handle: file.handle, offset: UInt64(offset) + UInt64(start), length: count)
            pending[try sendRequest(.read, payload: payload)] = index
        }
        while !pending.isEmpty {
            let (type, received) = try receive()
            var reply = received
            guard let index = pending.removeValue(forKey: try reply.getInt()) else { throw Failure.invalidResponse }
            let payload = try Self.checkedReply(type, reply, expecting: .data)
            let expected = UInt32(min(packetSize, length - index * packetSize))
            blocks[index] = try Self.readBytes(payload, length: expected)
        }

        var result = Data()
        result.reserveCapacity(length)
        for (index, block) in blocks.enumerated() {
            let start = index * packetSize
            let expected = min(packetSize, length - start)
            result.append(block)
            // A server may return less than requested even before EOF.
            while result.count < start + expected {
                let remaining = UInt32(start + expected - result.count)
                guard let bytes = try read(handle: file.handle, offset: UInt64(offset) + UInt64(result.count), length: remaining)
                else { throw Failure.incompleteFile }
                result.append(bytes)
            }
        }
        return result
    }

    func copy(_ file: ReadableFile, to url: URL, prefetched: [Int64: Data] = [:], checkCancellation: () throws -> Void) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var offset: Int64 = 0
        while offset < file.size {
            try checkCancellation()
            let length = Int(min(Int64(Self.rangeSize), file.size - offset))
            let data = try prefetched[offset] ?? readRange(file, offset: offset, length: length)
            guard data.count == length else { throw Failure.incompleteFile }
            try output.write(contentsOf: data)
            offset += Int64(data.count)
        }
        try output.close()
    }

    private func processFile(_ path: String) throws -> String? {
        do {
            let handle = try openForReading(path)
            defer { try? close(handle) }
            guard let bytes = try read(handle: handle, offset: 0, length: 4096) else { return nil }
            return String(data: bytes, encoding: .utf8)
        } catch Failure.status(2, _), Failure.status(3, _) {
            // Servers without Linux procfs still have a pinned SSH endpoint.
            return nil
        }
    }

    static func foregroundProcessGroup(from stat: String) -> UInt32? {
        guard let nameEnd = stat.lastIndex(of: ")") else { return nil }
        // The process name may contain spaces or parentheses. After it the
        // fields start at state (3), with tpgid in field 8.
        let fields = stat[stat.index(after: nameEnd)...].split(separator: " ")
        guard fields.count > 5 else { return nil }
        return UInt32(fields[5])
    }

    private func previewShellDirectory(pid: UInt32, fallback: String?) throws -> String {
        do {
            return try shellDirectory(pid: pid)
        } catch Failure.status(2, _), Failure.status(3, _), Failure.status(8, _) {
            guard let fallback else { throw Failure.unconfirmedDestination }
            try checkDirectory(fallback)
            return fallback
        }
    }

    func checkForegroundShell(pid: UInt32) throws {
        guard let stat = try processFile("/proc/\(pid)/stat"),
              let foreground = Self.foregroundProcessGroup(from: stat), foreground != pid,
              let name = try processFile("/proc/\(foreground)/comm") else { return }
        if name.trimmingCharacters(in: .whitespacesAndNewlines) == "ssh" {
            throw Failure.unconfirmedDestination
        }
    }

    // A client belongs to one pinned SSH subsystem. Revalidate the open handle
    // before every cache hit, including paths that have been replaced or relinked.
    private final class CachedFile {
        let modified: UInt32
        let data: Data

        init(modified: UInt32, data: Data) {
            self.modified = modified
            self.data = data
        }
    }

    private let previews: NSCache<NSData, CachedFile> = {
        let cache = NSCache<NSData, CachedFile>()
        cache.totalCostLimit = 24 * 1024 * 1024
        cache.countLimit = 32
        return cache
    }()

    typealias Prefetch = (ReadableFile) throws -> [Int64: Data]

    func download(_ path: String, to url: URL, maxBytes: Int, prefetch: Prefetch? = nil,
                  checkCancellation: () throws -> Void) throws {
        try checkCancellation()
        let file = try openRegularFile(path)
        defer { try? close(file) }
        guard file.size <= maxBytes else { throw Failure.fileTooLarge }
        let deadline = ContinuousClock.now + .seconds(60)
        try copyPreview(file, path: path, to: url, prefetch: prefetch) {
            try checkCancellation()
            guard .now < deadline else { throw Failure.timedOut }
        }
    }

    /// Returns true when the file was served from the session cache.
    @discardableResult
    func copyPreview(_ file: ReadableFile, path: String, to url: URL, prefetch: Prefetch? = nil,
                     checkCancellation: () throws -> Void) throws -> Bool {
        try checkCancellation()
        // SFTP v3 reports whole seconds. Do not cache a file while its current
        // timestamp can still cover several updates, or when no timestamp exists.
        let key = Data(path.utf8) as NSData
        guard file.size <= 16 * 1024 * 1024, let modified = file.modified, modified > 0,
              TimeInterval(modified) + 2 < Date().timeIntervalSince1970 else {
            previews.removeObject(forKey: key)
            try copy(file, to: url, prefetched: prefetch?(file) ?? [:], checkCancellation: checkCancellation)
            return false
        }
        if let hit = previews.object(forKey: key), hit.data.count == file.size, hit.modified == modified {
            try hit.data.write(to: url)
            return true
        }
        previews.removeObject(forKey: key)
        try copy(file, to: url, prefetched: prefetch?(file) ?? [:], checkCancellation: checkCancellation)
        try checkCancellation()
        if let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count == file.size {
            previews.setObject(CachedFile(modified: modified, data: data), forKey: key, cost: data.count)
        }
        return false
    }

    func directories(in path: String, matching prefix: String) throws -> [String] {
        var opened = try pathRequest(.openDirectory, path: path, expecting: .handle)
        let handle = try opened.getBytes()
        var request = Packet()
        request.put(handle)
        defer { try? close(handle) }
        var result: [String] = []
        var scanned = 0
        while true {
            var reply: Packet
            do {
                reply = try exchange(.readDirectory, payload: request, expecting: .names)
            } catch Failure.status(1, _) {
                return result.sorted()
            }
            let count = try reply.getInt()
            scanned += Int(count)
            guard scanned <= 20_000 else { throw Failure.listingTooLarge }
            guard count != 0 else { return result.sorted() }
            for _ in 0..<count {
                let name = String(data: try reply.getBytes(), encoding: .utf8)
                _ = try reply.getBytes()
                let mode = try reply.attributes().mode & 0o170000
                guard let name, name != ".", name != "..", !name.contains("/"),
                      name.rangeOfCharacter(from: .controlCharacters) == nil,
                      name.hasPrefix(prefix), prefix.hasPrefix(".") || !name.hasPrefix(".") else { continue }
                if mode == 0o040000 {
                    result.append(name)
                } else if mode == 0o120000 {
                    if (try? checkDirectory(path + "/" + name)) != nil { result.append(name) }
                }
            }
        }
    }

    func upload(
        _ url: URL, to directory: String, checkCancellation: () throws -> Void, progress: (UInt64) -> Void
    ) throws -> String {
        let metadata = try url.resourceValues(forKeys: [.isRegularFileKey])
        guard metadata.isRegularFile == true else { throw Failure.invalidPath }
        let local = try FileHandle(forReadingFrom: url)
        defer { try? local.close() }
        let base = directory == "/" ? "" : directory
        let temporaryPath = base + "/.ghostty-upload-" + UUID().uuidString
        var openRequest = Packet()
        openRequest.put(temporaryPath)
        openRequest.put(UInt32(2 | 8 | 32)) // WRITE, CREAT, EXCL
        openRequest.put(UInt32(4)) // permissions attribute
        openRequest.put(UInt32(0o600))
        var opened = try exchange(.open, payload: openRequest, expecting: .handle)
        let handle = try opened.getBytes()
        var handleOpen = true
        var published = false
        defer {
            if handleOpen { try? close(handle) }
            if !published { _ = try? pathRequest(.remove, path: temporaryPath, expecting: .status) }
        }

        var offset: UInt64 = 0
        while let bytes = try local.read(upToCount: 32 * 1024), !bytes.isEmpty {
            try checkCancellation()
            var request = Packet()
            request.put(handle)
            request.put(offset)
            request.put(bytes)
            _ = try exchange(.write, payload: request, expecting: .status)
            offset += UInt64(bytes.count)
            progress(offset)
        }
        try close(handle)
        handleOpen = false
        try checkCancellation()

        let filename = url.lastPathComponent
        let stem = (filename as NSString).deletingPathExtension
        let suffix = (filename as NSString).pathExtension
        for attempt in 1...1000 {
            let name = attempt == 1 ? filename : stem + " \(attempt)" + (suffix.isEmpty ? "" : "." + suffix)
            let finalPath = base + "/" + name
            var rename = Packet()
            rename.put(temporaryPath)
            rename.put(finalPath)
            do {
                // SFTP v3 RENAME fails if the destination exists. Do not use
                // the OpenSSH posix-rename extension, which replaces files.
                _ = try exchange(.rename, payload: rename, expecting: .status)
                published = true
                return finalPath
            } catch let error as Failure {
                guard case .status = error else { throw error }
                guard (try? pathRequest(.lstat, path: finalPath, expecting: .attributes)) != nil else {
                    throw error
                }
            }
        }
        throw Failure.status(4, "Could not find an unused name for \(filename).")
    }

    private func close(_ handle: Data) throws {
        var request = Packet()
        request.put(handle)
        _ = try exchange(.close, payload: request, expecting: .status)
    }

    private func pathRequest(_ type: Message, path: String, expecting: Message) throws -> Packet {
        var request = Packet()
        request.put(path)
        return try exchange(type, payload: request, expecting: expecting)
    }

    private func exchange(_ type: Message, payload: Packet, expecting: Message) throws -> Packet {
        let id = try sendRequest(type, payload: payload)
        let (replyType, received) = try receive()
        var reply = received
        guard try reply.getInt() == id else { throw Failure.invalidResponse }
        return try Self.checkedReply(replyType, reply, expecting: expecting)
    }

    private func sendRequest(_ type: Message, payload: Packet) throws -> UInt32 {
        sequence &+= 1
        var request = Packet()
        request.put(sequence)
        request.data.append(payload.data)
        try send(type, payload: request)
        return sequence
    }

    private static func checkedReply(_ replyType: Message, _ packet: Packet, expecting: Message) throws -> Packet {
        var reply = packet
        if replyType == .status {
            let code = try reply.getInt()
            if code != 0 {
                let detail = String(data: try reply.getBytes(), encoding: .utf8) ?? "Invalid server error text"
                throw Failure.status(code, detail)
            }
        }
        guard replyType == expecting else { throw Failure.invalidResponse }
        return reply
    }

    private func send(_ type: Message, payload: Packet) throws {
        var frame = Packet()
        frame.put(UInt32(payload.data.count + 1))
        frame.data.append(type.rawValue)
        frame.data.append(payload.data)
        try input.write(contentsOf: frame.data)
    }

    private func receive() throws -> (Message, Packet) {
        var header = Packet(try read(4))
        let size = Int(try header.getInt())
        guard size > 0, size <= 4 * 1024 * 1024 else { throw Failure.invalidResponse }
        let body = try read(size)
        guard let byte = body.first, let type = Message(rawValue: byte) else { throw Failure.invalidResponse }
        return (type, Packet(Data(body.dropFirst())))
    }

    private func read(_ count: Int) throws -> Data {
        let deadline = ContinuousClock.now + .seconds(15)
        let fd = output.fileDescriptor
        var result = Data(count: count)
        var offset = 0
        while offset < count {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let remaining = deadline - .now
            guard remaining > .zero else { throw Failure.timedOut }
            let milliseconds = remaining.components.seconds * 1000 + remaining.components.attoseconds / 1_000_000_000_000_000
            let ready = poll(&descriptor, 1, Int32(max(milliseconds, 1)))
            if ready < 0, errno == EINTR { continue }
            guard ready != 0 else { throw Failure.timedOut }
            guard ready > 0 else { throw Failure.connection }
            let readCount = result.withUnsafeMutableBytes {
                Darwin.read(fd, $0.baseAddress?.advanced(by: offset), count - offset)
            }
            if readCount < 0, errno == EINTR { continue }
            guard readCount > 0 else {
                var errorFD = pollfd(fd: diagnostics.fileDescriptor, events: Int16(POLLIN), revents: 0)
                if poll(&errorFD, 1, 0) > 0, errorFD.revents & Int16(POLLIN) != 0 {
                    let details = diagnostics.availableData
                    let message = (String(data: details.prefix(2048), encoding: .utf8) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !message.isEmpty { throw Failure.ssh(message) }
                }
                throw Failure.connection
            }
            offset += readCount
        }
        return result
    }
}
