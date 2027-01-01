import Darwin
import Foundation
import ImageIO

/// A bounded TIFF directory. Offsets are relative to the start of this
/// directory's container (EXIF, MPF or a manufacturer's MakerNote).
nonisolated struct PreviewDirectory {
    struct Entry {
        let tag: Int
        let count: Int
        let value: Int
    }

    static func olympusPreview(
        directory: (Int) -> PreviewDirectory?
    ) -> (offset: Int, length: Int)? {
        guard let settings = directory(12)?[0x2020], let info = directory(settings),
              info[0x0100] != 0, let offset = info[0x0101], let length = info[0x0102] else { return nil }
        return (offset, length)
    }

    let entries: [Entry]
    let next: Int

    subscript(tag: Int) -> Int? { entries.first { $0.tag == tag }?.value }

    init?(_ data: Data, at offset: Int, little: Bool) {
        guard let count = data.word(offset, little), count < 1024,
              offset + 2 + count * 12 <= data.count else { return nil }
        var fields: [Entry] = []
        for i in 0..<count {
            let start = offset + 2 + i * 12
            guard let tag = data.word(start, little),
                  let type = data.word(start + 2, little),
                  let n = data.long(start + 4, little),
                  let value = type == 3 && n == 1 ? data.word(start + 8, little) : data.long(start + 8, little)
            else { return nil }
            fields.append(Entry(tag: tag, count: n, value: value))
        }
        entries = fields
        next = data.long(offset + 2 + count * 12, little) ?? 0
    }
}

extension Data {
    nonisolated func word(_ offset: Int, _ little: Bool) -> Int? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        let n = withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self) }
        return Int(little ? n.littleEndian : n.bigEndian)
    }

    nonisolated func long(_ offset: Int, _ little: Bool) -> Int? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        let n = withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        return Int(little ? n.littleEndian : n.bigEndian)
    }

    nonisolated func littleEndianMarker(at offset: Int) -> Bool? {
        switch word(offset, false) {
        case 0x4949: true
        case 0x4d4d: false
        default: nil
        }
    }
}

/// Only cache locations and small inline JPEGs. Reading an HD preview is
/// deferred until the user opens the Filmstrip.
nonisolated struct CameraJPEG: Sendable {
    private var orientation: CGImagePropertyOrientation = .up
    private var thumbnail: Data?
    private var hd: Range<Int>?

    private enum Intermediate: Sendable {
        case inline(Data, letterboxed: Bool)
        case external(Range<Int>)
    }
    private var intermediate: Intermediate?
    private var aspectRatio: CGFloat?

    static func scan(_ url: URL, isCancelled: () -> Bool) -> CameraJPEG? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        _ = fcntl(handle.fileDescriptor, F_RDAHEAD, 0)
        guard !isCancelled(), let data = try? handle.read(upToCount: 128 * 1024), !isCancelled(),
              data.starts(with: [0xff, 0xd8]) else { return nil }
        var index = CameraJPEG()
        var cursor = 2
        while cursor + 4 <= data.count, data[cursor] == 0xff {
            cursor += 1
            if data[cursor] == 0xff { continue }
            let marker = data[cursor]
            cursor += 1
            guard marker != 0xda, marker != 0xd9, let length = data.word(cursor, false),
                  length >= 2, cursor + length <= data.count else { break }
            let payload = cursor + 2
            let end = cursor + length
            let segment = data[payload..<end]
            switch marker {
            case 0xe1 where segment.starts(with: "Exif\0\0".utf8):
                index.readEXIF(data.subdata(in: payload + 6..<end), base: payload + 6)
            case 0xe2 where segment.starts(with: "MPF\0".utf8):
                index.readMPF(data.subdata(in: payload + 4..<end), base: payload + 4)
            case 0xe2 where segment.starts(with: "FPXR\0".utf8),
                 0xe7 where segment.starts(with: "PENTAX".utf8):
                if let start = segment.range(of: Data([0xff, 0xd8, 0xff]))?.lowerBound,
                   let finish = data.range(of: Data([0xff, 0xd9]), options: .backwards, in: start..<end)?.upperBound {
                    index.intermediate = .inline(data.subdata(in: start..<finish), letterboxed: marker == 0xe2)
                }
            default: break
            }
            cursor = end
        }
        if let hd = index.hd {
            var info = stat()
            if !Self.payloadSize.contains(hd.count) ||
                (fstat(handle.fileDescriptor, &info) == 0 && hd.upperBound > info.st_size) {
                index.hd = nil
            }
        }
        return index
    }

    private mutating func readEXIF(_ data: Data, base: Int) {
        guard let little = data.littleEndianMarker(at: 0), let start = data.long(4, little),
              let root = PreviewDirectory(data, at: start, little: little) else { return }
        if let value = root[0x0112], let rotation = CGImagePropertyOrientation(rawValue: UInt32(value)) {
            orientation = rotation
        }
        if root.next > 0, let directory = PreviewDirectory(data, at: root.next, little: little),
           let offset = directory[0x0201], let size = directory[0x0202], offset + size <= data.count {
            thumbnail = data.subdata(in: offset..<offset + size)
        }
        guard let exifOffset = root[0x8769], let exif = PreviewDirectory(data, at: exifOffset, little: little) else { return }
        if let width = exif[0xa002], let height = exif[0xa003], height > 0 {
            aspectRatio = CGFloat(width) / CGFloat(height)
        }
        // Olympus stores its medium preview outside APP1, relative to the MakerNote.
        guard let note = exif[0x927c], note < data.count, data[note...].starts(with: "OLYMPUS\0".utf8),
              let order = data.littleEndianMarker(at: note + 8),
              let preview = PreviewDirectory.olympusPreview(directory: {
                  PreviewDirectory(data, at: note + $0, little: order)
              }) else { return }
        let offset = base + note + preview.offset
        intermediate = .external(offset..<offset + preview.length)
    }

    private mutating func readMPF(_ data: Data, base: Int) {
        guard let little = data.littleEndianMarker(at: 0), let start = data.long(4, little),
              let root = PreviewDirectory(data, at: start, little: little),
              let table = root.entries.first(where: { $0.tag == 0xb002 }),
              table.count >= 32, table.count.isMultiple(of: 16),
              table.value + table.count <= data.count else { return }
        // Skip the primary image. Nikon places VGA before HD. Ignore depth,
        // HDR gain maps and all other unrelated auxiliary images.
        for entry in stride(from: table.value + 16, to: table.value + table.count, by: 16) {
            guard let attributes = data.long(entry, little), let length = data.long(entry + 4, little),
                  let relative = data.long(entry + 8, little), relative > 0 else { continue }
            let offset = base + relative
            let range = offset..<offset + length
            switch attributes & 0x00ff_ffff {
            case 0x010002: hd = range
            case 0x010001: intermediate = .external(range)
            default: break
            }
        }
    }

    private static let payloadSize = 1024...4_194_304

    private func read(_ range: Range<Int>, from url: URL, isCancelled: () -> Bool) -> Data? {
        guard Self.payloadSize.contains(range.count),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var info = stat()
        guard !isCancelled(), fstat(handle.fileDescriptor, &info) == 0, range.upperBound <= info.st_size else { return nil }
        _ = fcntl(handle.fileDescriptor, F_RDAHEAD, 0)
        do {
            try handle.seek(toOffset: UInt64(range.lowerBound))
            guard !isCancelled(), let data = try handle.read(upToCount: range.count), data.count == range.count else { return nil }
            return data
        } catch { return nil }
    }

    private func decodeRange(_ range: Range<Int>, from url: URL, limit: Int) async -> PreviewExtractionResult? {
        let bytes = await BlockingIOExecutor.runCancellable { cancelled in
            read(range, from: url, isCancelled: cancelled)
        }
        return await decode(bytes, limit: limit)
    }

    private func decode(_ data: Data?, limit: Int) async -> PreviewExtractionResult? {
        guard let data, data.starts(with: [0xff, 0xd8]),
              data.range(of: Data([0xff, 0xd9]), options: .backwards) != nil,
              let result = await ImageDecoderActor.shared.decodeCameraJPEG(data, limit: limit, orientation: orientation)
        else { return nil }
        return PreviewExtractionResult(image: result.cgImage, jpegData: result.jpegData, strategy: .embeddedPreview)
    }

    func filmstrip(_ url: URL, limit: Int) async -> PreviewExtractionResult? {
        guard let hd, let result = await decodeRange(hd, from: url, limit: limit), let image = result.image,
              max(image.width, image.height) >= min(EmbeddedJPEG.hdEdge, limit) else { return nil }
        return result
    }

    func grid(limit: Int) async -> PreviewExtractionResult? {
        if case .inline = intermediate, let image = await inlineImage() {
            let scaled = MetalDownsampler.downsample(cgImage: image, maxPixelSize: limit)
            if let data = PreviewLoader.encodeToJPEG(cgImage: scaled) {
                return PreviewExtractionResult(image: scaled, jpegData: data, strategy: .embeddedPreview)
            }
        }
        guard let result = await decode(thumbnail, limit: limit) else { return nil }
        guard let image = result.image, let aspectRatio else { return result }
        let cropped = Self.removingBlackBars(image, aspectRatio: aspectRatio)
        guard cropped !== image, let data = PreviewLoader.encodeToJPEG(cgImage: cropped) else { return result }
        return PreviewExtractionResult(image: cropped, jpegData: data, strategy: .embeddedPreview)
    }

    func temporaryImage(_ url: URL) async -> CGImage? {
        // Do not spend a second round trip on VGA when HD is directly available.
        guard hd == nil else { return nil }
        if case .external(let range) = intermediate {
            return await decodeRange(range, from: url, limit: 1280)?.image
        }
        return await inlineImage()
    }

    private func inlineImage() async -> CGImage? {
        guard case .inline(let data, let letterboxed) = intermediate,
              let image = await decode(data, limit: 1280)?.image else { return nil }
        guard letterboxed, let aspectRatio else { return image }
        return Self.removingBlackBars(image, aspectRatio: aspectRatio)
    }

    static func removingBlackBars(_ image: CGImage, aspectRatio: CGFloat) -> CGImage {
        let normalizedRatio = aspectRatio > 1 ? aspectRatio : (aspectRatio > 0 ? 1 / aspectRatio : 0)
        guard normalizedRatio.isFinite, normalizedRatio > 1 else { return image }
        let portrait = image.height > image.width
        let width = max(image.width, image.height)
        let height = min(image.width, image.height)
        let inset = Int(((CGFloat(height) - CGFloat(width) / normalizedRatio) / 2).rounded(.up))
        guard inset >= 4, inset < height / 4 else { return image }
        // Check the actual border pixels before cropping letterboxed camera previews.
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return image }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        for row in 0..<(inset * 3 / 4) {
            for column in stride(from: 0, to: width, by: 4) {
                let start = portrait ? column * context.bytesPerRow : column
                let step = portrait ? 1 : context.bytesPerRow
                if bytes[start + row * step] > 20 || bytes[start + (height - 1 - row) * step] > 20 {
                    return image
                }
            }
        }
        return image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: image.height)
            .insetBy(dx: portrait ? CGFloat(inset) : 0, dy: portrait ? 0 : CGFloat(inset))) ?? image
    }
}

/// Shared by Grid and Filmstrip in a single pipeline. Limit retained header
/// fragments separately from the decoded-image budget.
actor CameraJPEGIndex {
    private final class Entry {
        let value: CameraJPEG
        init(_ value: CameraJPEG) { self.value = value }
    }
    private let headers = NSCache<NSURL, Entry>()

    init() { headers.countLimit = 128 }

    func header(for item: MediaItem) async -> CameraJPEG? {
        guard let file = item.cameraJPEGFile else { return nil }
        let url = file.url
        if let cached = headers.object(forKey: url as NSURL) { return cached.value }
        guard let header = await BlockingIOExecutor.runCancellable({ CameraJPEG.scan(url, isCancelled: $0) }),
              !Task.isCancelled else { return nil }
        headers.setObject(Entry(header), forKey: url as NSURL)
        return header
    }
}
