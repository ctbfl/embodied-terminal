import AVFoundation
import UniformTypeIdentifiers

/// Supplies AVFoundation with audio and video byte ranges from an open SFTP file.
final class RemoteVideoStream: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let asset: AVURLAsset
    let isAudio: Bool

    private let transfer: SSHFileTransfer
    private let contentType: String
    private let size: Int64
    private let cache: BlockCache
    private let queue = DispatchQueue(label: "dev.embodied.terminal.video-loader", qos: .userInitiated)
    private var requests: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]
    private var reads: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var waiting = Set<ObjectIdentifier>()
    private var cancelled = false
    private var paused = false
    private var bytesPerSecond = Double(8 * 1024 * 1024)

    static func open(path: String, transfer: SSHFileTransfer, limit: Int? = nil,
                     access: SSHFileTransfer.Access = .checkRemoteShell) async throws -> RemoteVideoStream {
        try await withTaskCancellationHandler {
            let file = try await transfer.perform(access: access) { client in
                let full = path.hasPrefix("~/") ? try client.realPath(".") + "/" + path.dropFirst(2) : path
                return try client.openRegularFile(full)
            }
            try Task.checkCancellation()
            if let limit, file.size > limit { throw SFTPClient.Failure.fileTooLarge }
            let stream = RemoteVideoStream(transfer: transfer, file: file, path: path)
            guard try await stream.asset.load(.isPlayable) else { throw CocoaError(.fileReadCorruptFile) }
            try Task.checkCancellation()
            return stream
        } onCancel: { transfer.cancel() }
    }

    init(transfer: SSHFileTransfer, file: SFTPClient.ReadableFile, path: String) {
        self.transfer = transfer
        size = file.size
        cache = BlockCache(file: file)
        let ext = (path as NSString).pathExtension.lowercased()
        let type = UTType(filenameExtension: ext) ?? .mpeg4Movie
        contentType = type.identifier
        isAudio = type.conforms(to: .audio)
        asset = AVURLAsset(url: URL(string: "embodied-sftp://video/\(UUID().uuidString).\(ext)")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    func configureReadAhead(duration: Double) {
        guard duration.isFinite, duration > 0 else { return }
        queue.async { [self] in
            // AVFoundation may ask for the entire remainder. Pace that request
            // so playing a short section doesn't pull down the whole video.
            bytesPerSecond = max(1024 * 1024, Double(size) / duration * 3)
        }
    }

    func setPaused(_ value: Bool) {
        queue.async { [self] in
            paused = value
            if !paused {
                let resume = waiting
                waiting.removeAll()
                for id in resume {
                    if let request = requests[id] { feed(request) }
                }
            }
        }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !cancelled else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = size
            info.isByteRangeAccessSupported = true
        }
        guard request.dataRequest != nil else {
            request.finishLoading()
            return true
        }
        requests[ObjectIdentifier(request)] = request
        feed(request)
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        remove(ObjectIdentifier(request))
    }

    static func remainingRange(size: Int64, requestedOffset: Int64, currentOffset: Int64, length: Int, toEnd: Bool)
        -> Range<Int64>? {
        guard requestedOffset >= 0, requestedOffset <= size, toEnd || length >= 0 else { return nil }
        let end = toEnd ? size : requestedOffset + min(size - requestedOffset, Int64(length))
        return min(end, max(requestedOffset, currentOffset))..<end
    }

    private func feed(_ request: AVAssetResourceLoadingRequest) {
        let id = ObjectIdentifier(request)
        guard !cancelled, requests[id] != nil, !request.isCancelled, !request.isFinished, let input = request.dataRequest else {
            remove(id)
            return
        }
        guard let range = Self.remainingRange(size: size, requestedOffset: input.requestedOffset, currentOffset: input.currentOffset,
                                              length: input.requestedLength, toEnd: input.requestsAllDataToEndOfResource) else {
            remove(id)
            request.finishLoading(with: SFTPClient.Failure.invalidResponse)
            return
        }
        if range.isEmpty {
            remove(id)
            request.finishLoading()
            return
        }
        if paused && range.lowerBound > input.requestedOffset {
            waiting.insert(id)
            return
        }
        let offset = range.lowerBound
        let length = Int(min(range.upperBound - offset, Int64(SFTPClient.rangeSize)))
        reads[id] = Task { [weak self, weak request, transfer, cache] in
            let result: Result<Data, Error>
            do {
                let bytes = try await transfer.perform(access: .existingHandle) { client in
                    try cache.read(client, offset: offset, length: length)
                }
                result = .success(bytes)
            } catch {
                result = .failure(error)
            }
            guard let self, !Task.isCancelled else { return }
            self.queue.async { [weak self, weak request] in
                guard let self, let request, self.requests[id] != nil, !request.isCancelled, !request.isFinished else { return }
                self.reads[id] = nil
                switch result {
                case .success(let bytes):
                    request.dataRequest?.respond(with: bytes)
                    if offset + Int64(bytes.count) == range.upperBound {
                        self.remove(id)
                        request.finishLoading()
                    } else {
                        let delay = Double(bytes.count) / self.bytesPerSecond
                        self.queue.asyncAfter(deadline: .now() + delay) { [weak self, weak request] in
                            if let request { self?.feed(request) }
                        }
                    }
                case .failure(let error):
                    self.finish(with: error)
                }
            }
        }
    }

    private func remove(_ id: ObjectIdentifier) {
        requests.removeValue(forKey: id)
        reads.removeValue(forKey: id)?.cancel()
        waiting.remove(id)
    }

    func cancel() {
        transfer.cancel()
        queue.async { [self] in finish(with: CancellationError()) }
    }

    private func finish(with error: Error) {
        guard !cancelled else { return }
        cancelled = true
        transfer.cancel()
        for task in reads.values { task.cancel() }
        for request in requests.values where !request.isCancelled && !request.isFinished {
            request.finishLoading(with: error)
        }
        reads.removeAll()
        requests.removeAll()
        waiting.removeAll()
    }

    deinit { transfer.cancel() }

    /// Accessed only by operations on the same serial SFTP transfer queue.
    private final class BlockCache: @unchecked Sendable {
        private let file: SFTPClient.ReadableFile
        private var blocks: [Int64: Data] = [:]
        private var accessOrder: [Int64] = []

        init(file: SFTPClient.ReadableFile) { self.file = file }

        func read(_ client: SFTPClient, offset: Int64, length: Int) throws -> Data {
            let blockSize = Int64(SFTPClient.rangeSize)
            let start = offset / blockSize * blockSize
            let block: Data
            if let cached = blocks[start] {
                block = cached
            } else {
                block = try client.readRange(file, offset: start, length: Int(min(blockSize, file.size - start)))
                if blocks.count >= 16 { blocks.removeValue(forKey: accessOrder.removeFirst()) }
                blocks[start] = block
            }
            accessOrder.removeAll { $0 == start }
            accessOrder.append(start)
            let index = Int(offset - start)
            return block.subdata(in: index..<min(index + length, block.count))
        }
    }
}
