import Foundation
import Testing
@testable import Ghostty

@Suite
struct SSHFileTransferTests {
    @Test func aRelayedTransferPinsBothHopsToTheirControlSockets() throws {
        let socket = "/tmp/embodied-ssh-0123456789abcdef0123456789abcdef/s"
        let route = SSHFileTransfer.Route(socket: socket, relayTarget: "compute-node")
        let arguments = SSHFileTransfer.arguments(for: .init(alias: "lab-via-gateway", route: route, shellPID: 100))
        #expect(arguments.contains(socket))
        #expect(arguments.contains("ProxyCommand=false"))
        #expect(Array(arguments.suffix(3).prefix(2)) == ["--", "lab-via-gateway"])
        let inner = try #require(arguments.last)
        #expect(inner.contains("-S \(socket)"))
        #expect(inner.contains("ProxyCommand=false"))
        #expect(inner.hasSuffix("-s -- compute-node sftp"))
    }

    @Test func foregroundShellGroupSupportsParenthesesInProcessNames() {
        #expect(SFTPClient.foregroundProcessGroup(from: "10 (a shell (login)) S 2 10 10 1 24 0") == 24)
        #expect(SFTPClient.foregroundProcessGroup(from: "10 (shell) S 2 10 10 0 -1 0") == nil)
    }

    @Test func absoluteClipboardPathDoesNotProbeTheRemoteProcessGroup() throws {
        let log = Pipe()
        try withSFTPServer(log: log) { client, root in
            let path = root.appendingPathComponent("chart.png")
            try Data([1]).write(to: path)
            let opened = try client.openClipboardPreviewFile(path.path, shellPID: 1234, lastShellDirectory: nil)
            try client.close(opened.file)
        }
        // macOS has no procfs, so checking for a successful open alone would
        // miss a regression that reads Linux process state before the file.
        let requests = try #require(String(data: log.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8))
        #expect(requests.contains("chart.png"))
        #expect(!requests.contains("/proc/"))
    }

    @Test func uploadsWithLiteralNamesAndKeepsBothFiles() throws {
        try withSFTPServer { client, root in
            let source = root.appendingPathComponent("report [final] + café.txt")
            let target = root.appendingPathComponent("remote folder")
            let payload = Data("agent input".utf8)
            try payload.write(to: source)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try client.checkDirectory(target.path)
            #expect(try client.directories(in: root.path, matching: "remote") == ["remote folder"])
            try client.checkDirectory(client.realPath("."))

            let first = try client.upload(source, to: target.path, checkCancellation: {}, progress: { _ in })
            let second = try client.upload(source, to: target.path, checkCancellation: {}, progress: { _ in })

            #expect((first as NSString).lastPathComponent == "report [final] + café.txt")
            #expect((second as NSString).lastPathComponent == "report [final] + café 2.txt")
            #expect(try Data(contentsOf: URL(fileURLWithPath: first)) == payload)
            #expect(try Data(contentsOf: URL(fileURLWithPath: second)) == payload)

            let download = root.appendingPathComponent("downloaded.txt")
            try client.download(second, to: download, maxBytes: 1024, checkCancellation: {})
            #expect(try Data(contentsOf: download) == payload)
        }
    }

    @Test func cancelledUploadRemovesItsTemporaryFile() throws {
        try withSFTPServer { client, root in
            let source = root.appendingPathComponent("large.bin")
            let target = root.appendingPathComponent("upload")
            try Data(repeating: 0x41, count: 96 * 1024).write(to: source)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            var written: UInt64 = 0

            #expect(throws: CancellationError.self) {
                _ = try client.upload(source, to: target.path, checkCancellation: {
                    if written > 0 { throw CancellationError() }
                }, progress: { written = $0 })
            }
            #expect(written > 0)
            #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        }
    }

    @Test func readsNonSequentialRangesFromOneHandleAndCopiesTheWholeFile() throws {
        try withSFTPServer { client, root in
            let original = root.appendingPathComponent("clip [final].mp4")
            let bytes = Data((0..<(SFTPClient.rangeSize + 41)).map { UInt8($0 % 251) })
            try bytes.write(to: original)
            let file = try client.openReadableFile(original.path)
            defer { try? client.close(file) }
            #expect(file.size == Int64(bytes.count))

            // Replacing the path must not mix a new file into an existing stream.
            try FileManager.default.moveItem(at: original, to: root.appendingPathComponent("previous.mp4"))
            try Data(repeating: 0, count: bytes.count).write(to: original)
            let tail = bytes.count - 77
            #expect(try client.readRange(file, offset: Int64(tail), length: 77) == bytes.suffix(77))
            #expect(try client.readRange(file, offset: 17, length: SFTPClient.rangeSize) ==
                    bytes.subdata(in: 17..<(17 + SFTPClient.rangeSize)))

            let copy = root.appendingPathComponent("copy.mp4")
            try client.copy(file, to: copy, checkCancellation: {})
            #expect(try Data(contentsOf: copy) == bytes)
        }
    }

    @Test func videoRequestsResumeAtTheCurrentOffsetAndClampToEndOfFile() {
        #expect(RemoteVideoStream.remainingRange(size: 100, requestedOffset: 20, currentOffset: 30, length: 15, toEnd: false) == 30..<35)
        #expect(RemoteVideoStream.remainingRange(size: 100, requestedOffset: 98, currentOffset: 0, length: .max, toEnd: false) == 98..<100)
        #expect(RemoteVideoStream.remainingRange(size: 100, requestedOffset: 20, currentOffset: 30, length: -1, toEnd: true) == 30..<100)
        #expect(RemoteVideoStream.remainingRange(size: 100, requestedOffset: 100, currentOffset: 100, length: 9, toEnd: false) == 100..<100)
        #expect(RemoteVideoStream.remainingRange(size: 100, requestedOffset: 101, currentOffset: 101, length: 9, toEnd: false) == nil)
    }

    @Test func clipboardPathsUseTheCurrentDirectoryAndValidateTheSameFilesAsAbsolutePaths() throws {
        try withSFTPServer { client, root in
            let first = root.appendingPathComponent("run A", isDirectory: true)
            let second = root.appendingPathComponent("run B", isDirectory: true)
            try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
            let filename = "results [final].txt"
            let firstFile = first.appendingPathComponent(filename)
            let secondFile = second.appendingPathComponent(filename)
            try Data("A".utf8).write(to: firstFile)
            try Data("B".utf8).write(to: secondFile)

            // macOS's local SFTP server lacks Linux procfs. The two targets
            // use the directories most recently reported by their shells.
            let relativeA = try client.openClipboardPreviewFile(filename, shellPID: .max, lastShellDirectory: first.path)
            defer { try? client.close(relativeA.file) }
            let relativeB = try client.openClipboardPreviewFile("./" + filename, shellPID: .max, lastShellDirectory: second.path)
            defer { try? client.close(relativeB.file) }
            let absolute = try client.openClipboardPreviewFile(firstFile.path, shellPID: .max, lastShellDirectory: second.path)
            defer { try? client.close(absolute.file) }
            #expect(relativeA.path == absolute.path)
            #expect(try client.readRange(relativeA.file, offset: 0, length: 1) == Data("A".utf8))
            #expect(try client.readRange(relativeB.file, offset: 0, length: 1) == Data("B".utf8))
            #expect(try client.readRange(absolute.file, offset: 0, length: 1) == Data("A".utf8))
            let parent = try client.openClipboardPreviewFile("../run A/" + filename, shellPID: .max, lastShellDirectory: second.path)
            defer { try? client.close(parent.file) }
            #expect(parent.path == absolute.path)

            #expect(throws: SFTPClient.Failure.self) {
                try client.openClipboardPreviewFile(filename, shellPID: .max, lastShellDirectory: nil)
            }
            #expect(throws: SFTPClient.Failure.self) {
                try client.openClipboardPreviewFile("missing.txt", shellPID: .max, lastShellDirectory: second.path)
            }
            #expect(throws: SFTPClient.Failure.self) {
                try client.openClipboardPreviewFile(second.appendingPathComponent("missing.txt").path,
                                                    shellPID: .max, lastShellDirectory: first.path)
            }
            try FileManager.default.createDirectory(at: second.appendingPathComponent("folder.txt"), withIntermediateDirectories: false)
            #expect(throws: SFTPClient.Failure.self) {
                try client.openClipboardPreviewFile("folder.txt", shellPID: .max, lastShellDirectory: second.path)
            }
        }
    }

    @Test func imageCacheIsScopedToTheConnectionAndRevalidatesMetadata() throws {
        try withSFTPServer { client, root in
            let original = root.appendingPathComponent("plot.png")
            let destination = root.appendingPathComponent("copy.png")
            let first = try MarkdownImageTests.png()
            let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
            func update(_ bytes: Data, at date: Date) throws {
                try bytes.write(to: original, options: .atomic)
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: original.path)
            }
            func copy(_ sftp: SFTPClient) throws -> Bool {
                let handle = try sftp.openRegularFile(original.path)
                defer { try? sftp.close(handle) }
                return try sftp.copyPreview(handle, path: original.path, to: destination, checkCancellation: {})
            }
            try update(first, at: timestamp)
            #expect(try !copy(client))
            try FileManager.default.removeItem(at: destination)
            #expect(try copy(client))
            #expect(try Data(contentsOf: destination) == first)
            let image = try MarkdownMediaSource.remoteImage(client: client, path: original.path,
                                                            maxBytes: first.count, maxEdge: 240, check: {})
            #expect(image.width == 240 && image.height == 120)
            try withSFTPServer { other, _ in
                let hit = try copy(other)
                #expect(!hit)
            }
            let replacement = Data(repeating: 24, count: first.count)
            try update(replacement, at: timestamp.addingTimeInterval(1))
            #expect(try !copy(client))
            #expect(try Data(contentsOf: destination) == replacement)
            try update(Data([1, 2]), at: timestamp.addingTimeInterval(1))
            #expect(try !copy(client))
            try update(Data([3, 4]), at: Date())
            #expect(try !copy(client))
            #expect(try !copy(client))
            #expect(try Data(contentsOf: destination) == Data([3, 4]))
            try FileManager.default.removeItem(at: original)
            #expect(throws: SFTPClient.Failure.self) { try copy(client) }
        }
    }

    @Test func downloadsPipelineMultipleRangesAndCheckLimitsBeforeCreatingFiles() throws {
        try withSFTPServer { client, root in
            let original = root.appendingPathComponent("large.png")
            let target = root.appendingPathComponent("result.png")
            let bytes = Data((0..<(SFTPClient.rangeSize * 2 + 987)).map { UInt8($0 % 251) })
            try bytes.write(to: original)
            #expect(throws: SFTPClient.Failure.self) {
                try client.download(original.path, to: target, maxBytes: bytes.count - 1, checkCancellation: {})
            }
            #expect(!FileManager.default.fileExists(atPath: target.path))
            try client.download(original.path, to: target, maxBytes: bytes.count, checkCancellation: {})
            #expect(try Data(contentsOf: target) == bytes)
        }
    }

    @Test func largePDFShowsItsFirstPageAndReusesTheFetchedBlocks() throws {
        try withSFTPServer { client, root in
            let input = root.appendingPathComponent("sample.pdf")
            let output = root.appendingPathComponent("copy.pdf")
            let content = "1 0 0 rg 0 0 200 100 re f\n"
            let objects = [
                "<< /Type /Catalog /Pages 2 0 R >>",
                "<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Resources << >> /Contents 4 0 R >>",
                "<< /Length \(content.utf8.count) >>\nstream\n\(content)endstream",
            ]
            var pdf = "%PDF-1.4\n"
            var table = "xref\n0 5\n0000000000 65535 f \n"
            for (index, object) in objects.enumerated() {
                table += String(format: "%010d 00000 n \n", pdf.utf8.count)
                pdf += "\(index + 1) 0 obj\n\(object)\nendobj\n"
            }
            pdf += String(repeating: "% padding\n", count: 500_000)
            let offset = pdf.utf8.count
            pdf += table + "trailer\n<< /Size 5 /Root 1 0 R >>\nstartxref\n\(offset)\n%%EOF\n"
            try Data(pdf.utf8).write(to: input)
            let transfer = SSHFileTransfer(source: .init(alias: "example", route: .init(socket: "/unused", relayTarget: nil), shellPID: 9))
            let delivered = PageDelivery()
            let prefetch = PDFPreview.prefetch(client: client, transfer: transfer) { frame in
                #expect(frame.width == 808 && frame.height == 432)
                #expect(!FileManager.default.fileExists(atPath: output.path))
                delivered.fulfill()
            }
            try client.download(input.path, to: output, maxBytes: pdf.utf8.count, prefetch: prefetch, checkCancellation: {})
            #expect(delivered.wasCalled)
            #expect(try Data(contentsOf: output) == Data(pdf.utf8))
        }
    }

    private final class PageDelivery: @unchecked Sendable {
        private let lock = NSLock()
        private var called = false
        var wasCalled: Bool { lock.withLock { called } }
        func fulfill() { lock.withLock { called = true } }
    }

    private func withSFTPServer(
        log: Pipe? = nil,
        _ body: (SFTPClient, URL) throws -> Void
    ) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let input = Pipe()
        let output = Pipe()
        let diagnostics = log ?? Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/libexec/sftp-server")
        if log != nil { process.arguments = ["-e", "-l", "INFO"] }
        process.standardInput = input
        process.standardOutput = output
        process.standardError = diagnostics
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }

        let client = try SFTPClient(input: input.fileHandleForWriting, output: output.fileHandleForReading,
                                    diagnostics: diagnostics.fileHandleForReading)
        try body(client, root)
    }
}
