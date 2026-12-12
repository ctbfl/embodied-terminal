import CoreGraphics
import Foundation

/// Most PDFs keep the first page near the start and the cross-reference table
/// near the end. Never issue network requests from a Core Graphics callback.
final class PDFPreview {
    private let size: Int64
    private let blocks: [Int64: Data]
    private let lock = NSLock()
    private var missing = false

    init(size: Int64, blocks: [Int64: Data]) {
        self.size = size
        self.blocks = blocks
    }

    static func prefetch(client: SFTPClient, transfer: SSHFileTransfer,
                         display: @escaping @Sendable (CGImage) -> Void) -> SFTPClient.Prefetch {
        { file in
            let step = Int64(SFTPClient.rangeSize)
            guard file.size >= 8 * step else { return [:] }
            var blocks: [Int64: Data] = [:]
            let tail = (file.size - 1) / step * step
            for offset in [0, tail - step, tail] {
                try transfer.checkCancellation()
                blocks[offset] = try client.readRange(file, offset: offset, length: Int(min(step, file.size - offset)))
            }
            try transfer.checkCancellation()
            if let image = PDFPreview(size: file.size, blocks: blocks).firstPage() { display(image) }
            return blocks
        }
    }

    private func read(into buffer: UnsafeMutableRawPointer, offset: Int64, count: Int) -> Int {
        guard offset >= 0, offset < size, count > 0 else { return 0 }
        var copied = 0
        let step = Int64(SFTPClient.rangeSize)
        while copied < count && Int64(copied) < size - offset {
            let position = offset + Int64(copied)
            let start = position / step * step
            let index = Int(position - start)
            guard let data = blocks[start], index < data.count else {
                lock.withLock { missing = true }
                break
            }
            let length = min(data.count - index, count - copied)
            data.copyBytes(to: buffer.advanced(by: copied).assumingMemoryBound(to: UInt8.self),
                           from: index..<(index + length))
            copied += length
        }
        return copied
    }

    func firstPage() -> CGImage? {
        var callbacks = CGDataProviderDirectCallbacks(
            version: 0, getBytePointer: nil, releaseBytePointer: nil,
            getBytesAtPosition: { info, buffer, offset, length in
                guard let info else { return 0 }
                return Unmanaged<PDFPreview>.fromOpaque(info).takeUnretainedValue()
                    .read(into: buffer, offset: offset, count: length)
            },
            releaseInfo: { info in
                if let info { Unmanaged<PDFPreview>.fromOpaque(info).release() }
            })
        let info = Unmanaged.passRetained(self)
        guard let provider = CGDataProvider(directInfo: info.toOpaque(), size: size, callbacks: &callbacks) else {
            info.release()
            return nil
        }
        guard let document = CGPDFDocument(provider), !document.isEncrypted, let page = document.page(at: 1),
              let context = CGContext(data: nil, width: 808, height: 432, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: context.width, height: context.height)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: bounds, rotate: 0, preserveAspectRatio: true))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(page.getBoxRect(.cropBox))
        context.drawPDFPage(page)
        guard !lock.withLock({ missing }) else { return nil }
        return context.makeImage()
    }
}
