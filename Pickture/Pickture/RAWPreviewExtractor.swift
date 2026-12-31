import CoreGraphics
#if canImport(Darwin)
import Darwin
#endif
import Foundation
import ImageIO

nonisolated struct EmbeddedJPEG: Sendable {
    static let gridEdge = 360
    static let hdEdge = 1600
    static let intermediateEdge = 480

    let data: Data
    let edge: Int
    let orientation: CGImagePropertyOrientation?

    func cacheKey(for previewKey: String) -> String {
        edge >= Self.hdEdge ? previewKey : Self.intermediateKey(for: previewKey)
    }

    static func intermediateKey(for previewKey: String) -> String {
        previewKey + "#intermediate"
    }
}

public nonisolated struct RAWPreviewExtraction: Sendable {
    public let cgImage: CGImage
    public let jpegData: Data
    // A Grid decode may already have fetched a larger JPEG. Retain its
    // original bytes for the caller without enlarging the thumbnail cache.
    var embedded: EmbeddedJPEG?

    public init(cgImage: CGImage, jpegData: Data) {
        self.cgImage = cgImage
        self.jpegData = jpegData
    }
}

/// Zero-transcode, targeted byte-range preview extractor for RAW container formats
/// (Sony .ARW, Nikon .NEF, Canon .CR3, Fujifilm .RAF, Olympus .ORF, Adobe .DNG).
///
/// Instead of streaming entire 40–85 MB RAW containers over the network to demosaic,
/// this parser reads container headers, locates embedded JPEG preview stream byte ranges,
/// reads only the JPEG slice via `FileHandle.seek`, and decodes directly via ImageIO.
public nonisolated enum RAWPreviewExtractor {
    public static let tiffInitialBufferSize = 131_072 // 128 KB upfront buffer
    public static let cr3InitialBufferSize = 131_072  // 128 KB upfront buffer
    public static let rafInitialBufferSize = 160      // 160 bytes upfront buffer
    public static let maxEmbeddedPreviewByteLength = 64 * 1024 * 1024 // 64 MB safety cap

    private enum ProbeOutcome {
        case extracted(RAWPreviewExtraction)
        case matchedFormatNoPreview
        case wrongFormat
    }

    @concurrent
    public static func extractEmbeddedPreview(
        from url: URL, maxPixelSize: Int = 4096, preferNetworkPreview: Bool = false
    ) async -> RAWPreviewExtraction? {
        guard !Task.isCancelled else { return nil }
        return await BlockingIOExecutor.runCancellable(qos: .userInitiated) { isCancelled in
            guard !isCancelled() else { return nil }
            let ext = url.pathExtension.lowercased()

            let ranRAF = (ext == "raf")
            let ranCR3 = (ext == "cr3")
            let ranTIFF = (!ranRAF && !ranCR3)

            let primaryOutcome: ProbeOutcome
            if ranRAF {
                primaryOutcome = extractRAF(url: url, maxPixelSize: maxPixelSize, isCancelled: isCancelled)
            } else if ranCR3 {
                primaryOutcome = extractCR3(url: url, maxPixelSize: maxPixelSize, isCancelled: isCancelled)
            } else {
                // TIFF-based (ARW, NEF, DNG, CR2, ORF, PEF, RW2, etc.)
                primaryOutcome = extractTIFFBased(url: url, maxPixelSize: maxPixelSize, preferNetworkPreview: preferNetworkPreview, isCancelled: isCancelled)
            }

            switch primaryOutcome {
            case .extracted(let result):
                return result
            case .matchedFormatNoPreview:
                // Format magic matched but container has no extractable embedded preview;
                // do not waste SMB round-trips re-opening the same file under other container formats.
                return nil
            case .wrongFormat:
                break
            }

            // Generic fallback probes only if extension/format magic was ambiguous,
            // never re-running a parser that already ran.
            guard !isCancelled() else { return nil }
            if !ranRAF {
                switch extractRAF(url: url, maxPixelSize: maxPixelSize, isCancelled: isCancelled) {
                case .extracted(let result): return result
                case .matchedFormatNoPreview: return nil
                case .wrongFormat: break
                }
            }
            guard !isCancelled() else { return nil }
            if !ranCR3 {
                switch extractCR3(url: url, maxPixelSize: maxPixelSize, isCancelled: isCancelled) {
                case .extracted(let result): return result
                case .matchedFormatNoPreview: return nil
                case .wrongFormat: break
                }
            }
            guard !isCancelled() else { return nil }
            if !ranTIFF {
                if case .extracted(let result) = extractTIFFBased(url: url, maxPixelSize: maxPixelSize, preferNetworkPreview: preferNetworkPreview, isCancelled: isCancelled) {
                    return result
                }
            }
            return nil
        }
    }

    // MARK: - Fujifilm RAF

    private static func extractRAF(
        url: URL,
        maxPixelSize: Int,
        isCancelled: () -> Bool
    ) -> ProbeOutcome {
        guard !isCancelled() else { return .matchedFormatNoPreview }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .wrongFormat }
        defer { try? handle.close() }
        _ = fcntl(handle.fileDescriptor, F_RDAHEAD, 0)

        guard let headerData = try? handle.read(upToCount: rafInitialBufferSize), headerData.count >= 92 else {
            return .wrongFormat
        }

        // Verify RAF magic: "FUJIFILMCCD-RAW"
        guard let magic = String(data: headerData.prefix(15), encoding: .ascii),
              magic.hasPrefix("FUJIFILMCCD-RAW") else {
            return .wrongFormat
        }

        guard !isCancelled() else { return .matchedFormatNoPreview }

        // JPEG offset (4 bytes big-endian) at 84 (0x54) and length at 88 (0x58)
        let offset = headerData.withUnsafeBytes { ptr in
            ptr.loadUnaligned(fromByteOffset: 84, as: UInt32.self).bigEndian
        }
        let length = headerData.withUnsafeBytes { ptr in
            ptr.loadUnaligned(fromByteOffset: 88, as: UInt32.self).bigEndian
        }

        let size = fileSize(of: handle)
        guard offset >= 92,
              length > 1024,
              UInt64(length) <= UInt64(maxEmbeddedPreviewByteLength),
              UInt64(offset) <= size,
              UInt64(length) <= size - UInt64(offset) else {
            return .matchedFormatNoPreview
        }

        do {
            try handle.seek(toOffset: UInt64(offset))
            guard !isCancelled() else { return .matchedFormatNoPreview }
            guard let jpegData = try handle.read(upToCount: Int(length)), jpegData.count >= 4 else {
                return .matchedFormatNoPreview
            }
            // Check SOI: 0xFF 0xD8
            guard jpegData[0] == 0xFF, jpegData[1] == 0xD8 else { return .matchedFormatNoPreview }
            guard !isCancelled() else { return .matchedFormatNoPreview }

            // Check embedded JPEG EXIF orientation in RAM first to avoid an extra
            // remote CGImageSourceCreateWithURL open over SMB on 100% of Fuji .RAF files.
            let containerOrientation: CGImagePropertyOrientation?
            if jpegHasExplicitOrientation(data: jpegData) {
                containerOrientation = nil
            } else {
                containerOrientation = PreviewLoader.extractContainerOrientation(from: nil, prefixData: nil, url: url)
            }
            if let result = decodeJPEG(data: jpegData, maxPixelSize: maxPixelSize, fallbackOrientation: containerOrientation) {
                return .extracted(result)
            }
        } catch {
            return .matchedFormatNoPreview
        }

        return .matchedFormatNoPreview
    }

    // MARK: - Canon CR3 (ISOBMFF)

    private static func extractCR3(
        url: URL,
        maxPixelSize: Int,
        isCancelled: () -> Bool
    ) -> ProbeOutcome {
        guard !isCancelled() else { return .matchedFormatNoPreview }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .wrongFormat }
        defer { try? handle.close() }
        _ = fcntl(handle.fileDescriptor, F_RDAHEAD, 0)

        // Read initial container chunk to locate PRVW box (typically in first 96KB - 128KB)
        let searchSize = cr3InitialBufferSize
        guard let chunk = try? handle.read(upToCount: searchSize), chunk.count > 16 else {
            return .wrongFormat
        }

        // Verify ISOBMFF 'ftyp' box header at byte offset 4
        guard chunk[4] == 0x66, chunk[5] == 0x74, chunk[6] == 0x79, chunk[7] == 0x70 else {
            return .wrongFormat
        }

        guard !isCancelled() else { return .matchedFormatNoPreview }

        let size = fileSize(of: handle)
        let reader = TIFFStreamReader(handle: handle, initialBuffer: chunk)
        guard let box = canonPreviewBox(reader, size: size, isCancelled: isCancelled),
              !isCancelled(),
              let data = readValidatedJPEGPayload(offset: box.offset, length: box.length, fileSize: size, reader: reader),
              !isCancelled() else { return .matchedFormatNoPreview }
        var orientation: CGImagePropertyOrientation?
        if !jpegHasExplicitOrientation(data: data) {
            if let start = chunk.range(of: Data("CMT1".utf8))?.upperBound {
                orientation = PreviewLoader.extractTIFFOrientation(from: chunk.subdata(in: start..<min(chunk.count, start + 4096)))
            }
            if orientation == nil {
                orientation = PreviewLoader.extractContainerOrientation(from: nil, url: url)
            }
        }
        guard let result = decodeJPEG(data: data, maxPixelSize: maxPixelSize, fallbackOrientation: orientation)
        else { return .matchedFormatNoPreview }
        return .extracted(result)
    }

    /// Skip large metadata boxes by size. Canon wraps PRVW in a UUID box.
    private static func canonPreviewBox(
        _ reader: TIFFStreamReader, size: UInt64, isCancelled: () -> Bool
    ) -> (offset: UInt64, length: UInt64)? {
        var cursor: UInt64 = 0
        for _ in 0..<24 {
            guard !isCancelled(), cursor < 8 * 1024 * 1024, cursor + 8 <= size,
                  let header = reader.readBytes(at: cursor, length: Int(min(size - cursor, 64))),
                  let length = header.long(0, false) else { break }
            let type = header[4..<8]
            if type.elementsEqual("mdat".utf8) { break }
            var boxSize = UInt64(length)
            if length == 1 {
                guard header.count >= 16 else { break }
                boxSize = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).bigEndian }
            }
            guard boxSize >= (length == 1 ? 16 : 8), boxSize <= size - cursor else { break }
            if type.elementsEqual("uuid".utf8) || type.elementsEqual("PRVW".utf8),
               let marker = header.range(of: Data("PRVW".utf8))?.lowerBound, marker >= 4,
               let bytes = header.long(marker - 4, false), bytes > 24, marker - 4 + bytes <= boxSize {
                return (cursor + UInt64(marker + 20), UInt64(bytes - 24))
            }
            cursor += boxSize
        }
        // Some older containers have nonstandard wrapping inside the initial header.
        let chunk = reader.initialBuffer
        guard let marker = chunk.range(of: Data("PRVW".utf8))?.lowerBound, marker >= 4,
              let bytes = chunk.long(marker - 4, false), bytes > 24 else { return nil }
        return (UInt64(marker + 20), UInt64(bytes - 24))
    }

    // MARK: - TIFF-Based (ARW, NEF, DNG, ORF, CR2, RW2)

    private static func fileSize(of handle: FileHandle) -> UInt64 {
        // Use the open file for bounds checks. Looking up the URL again can
        // cost several serial metadata round trips over SMB.
        var info = stat()
        if fstat(handle.fileDescriptor, &info) == 0, info.st_size >= 0 {
            return UInt64(info.st_size)
        }
        return (try? handle.seekToEnd()) ?? 0
    }

    private static func extractTIFFBased(
        url: URL,
        maxPixelSize: Int,
        preferNetworkPreview: Bool,
        isCancelled: () -> Bool
    ) -> ProbeOutcome {
        guard !isCancelled() else { return .matchedFormatNoPreview }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .wrongFormat }
        defer { try? handle.close() }
        _ = fcntl(handle.fileDescriptor, F_RDAHEAD, 0)

        // Sony stores the screen JPEG and orientation directly in IFD0.
        // Avoid fetching the small thumbnail and distant sensor
        // SubIFD when the primary JPEG already supplies enough detail.
        let primaryFirst = url.pathExtension.lowercased() == "arw"
            && maxPixelSize <= MediaPipeline.filmstripPreviewSize
        let headerSize = primaryFirst || url.pathExtension.lowercased() == "orf" ? 16 * 1024 : tiffInitialBufferSize
        guard let reader = try? TIFFStreamReader(handle: handle, upfrontBufferSize: headerSize) else {
            return .wrongFormat
        }
        guard reader.initialBuffer.count >= 8 else { return .wrongFormat }

        let b0 = reader.initialBuffer[0]
        let b1 = reader.initialBuffer[1]
        guard (b0 == 0x49 && b1 == 0x49) || (b0 == 0x4D && b1 == 0x4D) else {
            return .wrongFormat
        }

        guard !isCancelled() else { return .matchedFormatNoPreview }

        let size = fileSize(of: handle)

        if primaryFirst {
            if let primary = parseTIFFHeader(reader: reader, fileSize: size, primaryOnly: true, isCancelled: isCancelled),
               let orientation = primary.orientation, let jpeg = primary.candidates.first,
               !isCancelled(),
               let data = readValidatedJPEGPayload(
                   offset: UInt64(jpeg.offset), length: UInt64(jpeg.length), fileSize: size, reader: reader
               ),
               !isCancelled(),
               let result = decodeJPEG(data: data, maxPixelSize: maxPixelSize, fallbackOrientation: orientation),
               max(result.cgImage.width, result.cgImage.height) >= min(EmbeddedJPEG.hdEdge, maxPixelSize) {
                return .extracted(result)
            }
            // An unfamiliar layout or a small IFD0 thumbnail still gets the
            // normal bounded TIFF search, including the other buffered JPEGs.
            guard !isCancelled() else { return .matchedFormatNoPreview }
            reader.extendHeader(to: Int(min(size, UInt64(tiffInitialBufferSize))))
        }

        guard let parseResult = parseTIFFHeader(reader: reader, fileSize: size, includeSmall: maxPixelSize < 1024, isCancelled: isCancelled) else {
            return .matchedFormatNoPreview
        }

        let preferSmallestSufficient = maxPixelSize < 1024

        enum CandidateStep {
            case extracted(RAWPreviewExtraction)
            case cancelled
            case next
        }

        func processCandidate(
            _ cand: (offset: UInt32, length: UInt32),
            onPayload: (Data) -> CandidateStep
        ) -> CandidateStep {
            autoreleasepool {
                guard !isCancelled() else { return .cancelled }
                guard let data = readValidatedJPEGPayload(
                    offset: UInt64(cand.offset),
                    length: UInt64(cand.length),
                    fileSize: size,
                    reader: reader
                ) else {
                    return .next
                }
                guard !isCancelled() else { return .cancelled }
                return onPayload(data)
            }
        }

        if preferSmallestSufficient {
            // For grid/filmstrip thumbnails (< 1024px), scan candidates ascending by byte length
            // and pick the smallest embedded JPEG whose dimensions satisfy maxPixelSize,
            // avoiding multi-MB full-resolution preview downloads over SMB.
            let ascendingCandidates = parseResult.candidates.sorted { $0.length < $1.length }
            var bestSubTargetData: Data? = nil

            for cand in ascendingCandidates {
                let step = processCandidate(cand) { data in
                    let maxDim = jpegPixelMaxDimension(data: data) ?? 0
                    if maxDim >= maxPixelSize {
                        if let result = decodeJPEG(data: data, maxPixelSize: maxPixelSize, fallbackOrientation: parseResult.orientation) {
                            return .extracted(result)
                        }
                    } else {
                        bestSubTargetData = data
                    }
                    return .next
                }
                switch step {
                case .extracted(let extraction): return .extracted(extraction)
                case .cancelled: return .matchedFormatNoPreview
                case .next: break
                }
            }

            if let fallbackData = bestSubTargetData, !isCancelled(),
               let result = decodeJPEG(data: fallbackData, maxPixelSize: maxPixelSize, fallbackOrientation: parseResult.orientation) {
                return .extracted(result)
            }
        } else {
            var best: RAWPreviewExtraction?
            var bestDimension = 0
            // NEF can have both an HD preview and a multi-megabyte JPEG.
            // Use size only to order reads, then verify the decoded dimensions.
            let preferHD = preferNetworkPreview && url.pathExtension.lowercased() == "nef" && maxPixelSize <= MediaPipeline.filmstripPreviewSize
            let candidates = parseResult.candidates.sorted { lhs, rhs in
                if preferHD {
                    let band: Range<UInt32> = 100_000..<1_800_000
                    if band.contains(lhs.length) != band.contains(rhs.length) { return band.contains(lhs.length) }
                }
                return lhs.length > rhs.length
            }
            for cand in candidates {
                guard !isCancelled() else { return .matchedFormatNoPreview }
                if bestDimension >= EmbeddedJPEG.hdEdge && !reader.isInInitialBuffer(at: UInt64(cand.offset), length: Int(cand.length)) {
                    continue
                }
                let step = processCandidate(cand) { data in
                    if best != nil, let dimension = jpegPixelMaxDimension(data: data), dimension <= bestDimension {
                        return .next
                    }
                    guard let result = decodeJPEG(data: data, maxPixelSize: maxPixelSize, fallbackOrientation: parseResult.orientation) else {
                        return .next
                    }
                    let dimension = max(result.cgImage.width, result.cgImage.height)
                    guard dimension > bestDimension else { return .next }
                    if dimension >= maxPixelSize || (preferHD && dimension >= EmbeddedJPEG.hdEdge) { return .extracted(result) }
                    best = result
                    bestDimension = dimension
                    return .next
                }
                switch step {
                case .extracted(let extraction): return .extracted(extraction)
                case .cancelled: return .matchedFormatNoPreview
                case .next: break
                }
            }
            if let best, !isCancelled() { return .extracted(best) }
        }

        return .matchedFormatNoPreview
    }

    private static func readValidatedJPEGPayload(
        offset: UInt64,
        length: UInt64,
        fileSize: UInt64,
        reader: TIFFStreamReader
    ) -> Data? {
        guard length <= UInt64(maxEmbeddedPreviewByteLength),
              offset <= fileSize,
              length <= fileSize - offset else {
            return nil
        }
        guard let data = reader.readPayload(at: offset, length: Int(length)),
              data.count == length, data.count >= 4,
              data[0] == 0xFF,
              data[1] == 0xD8 else {
            return nil
        }
        return data
    }

    internal static func parseTIFFHeader(
        reader: TIFFStreamReader,
        fileSize: UInt64,
        primaryOnly: Bool = false,
        includeSmall: Bool = false,
        isCancelled: () -> Bool = { false }
    ) -> TIFFHeaderParseResult? {
        guard reader.initialBuffer.count >= 8 else { return nil }

        guard let little = reader.initialBuffer.littleEndianMarker(at: 0),
              let first = reader.initialBuffer.long(4, little), first >= 8 else { return nil }
        var candidates: [(offset: UInt32, length: UInt32)] = []
        var containerOrientation: CGImagePropertyOrientation?
        var toVisit = [first]
        var visited = Set<Int>()

        func append(_ start: Int?, _ size: Int?) {
            guard let start, let size, size > 1024, size <= maxEmbeddedPreviewByteLength,
                  let offset = UInt32(exactly: start), UInt64(offset) + UInt64(size) <= fileSize else { return }
            candidates.append((offset, UInt32(size)))
        }

        while !toVisit.isEmpty && visited.count < 30 {
            guard !isCancelled() else { return nil }
            toVisit.sort()
            let offset = toVisit.removeFirst()
            guard offset > 0, offset < fileSize, visited.insert(offset).inserted,
                  let directory = reader.directory(at: offset, little: little) else { continue }
            if containerOrientation == nil, let value = directory[0x0112] {
                containerOrientation = CGImagePropertyOrientation(rawValue: UInt32(value))
            }
            append(directory[0x0201], directory[0x0202])
            if primaryOnly { break }

            // DNG stores both sensor data and reduced JPEGs in strips. Never
            // treat a sensor strip or a fragmented image as a display JPEG.
            if directory[0xfe] == 1, directory[0x0103] == 7,
               let strip = directory.entries.first(where: { $0.tag == 0x111 && $0.count == 1 }),
               let length = directory.entries.first(where: { $0.tag == 0x117 && $0.count == 1 }) {
                append(strip.value, length.value)
            }
            if let sub = directory.entries.first(where: { $0.tag == 0x014a }) {
                if sub.count == 1 {
                    toVisit.append(sub.value)
                } else if (2..<20).contains(sub.count),
                          let offsets = reader.readBytes(at: UInt64(sub.value), length: sub.count * 4) {
                    for i in 0..<sub.count {
                        if let value = offsets.long(i * 4, little), value > 0 { toVisit.append(value) }
                    }
                }
            }
            if directory.next != 0 { toVisit.append(directory.next) }
            if let exif = directory[0x8769] { toVisit.append(exif) }
            if let note = directory[0x927c] ?? directory[0xc634],
               let preview = reader.makerPreview(at: note, includeSmall: includeSmall) {
                append(preview.offset, preview.length)
            }
        }

        return TIFFHeaderParseResult(
            candidates: candidates,
            orientation: containerOrientation,
            headerReadCount: reader.readCount
        )
    }

    // MARK: - TIFF Stream Reader & Types

    nonisolated internal struct TIFFHeaderParseResult: Sendable {
        public let candidates: [(offset: UInt32, length: UInt32)]
        public let orientation: CGImagePropertyOrientation?
        public let headerReadCount: Int

        public init(
            candidates: [(offset: UInt32, length: UInt32)],
            orientation: CGImagePropertyOrientation?,
            headerReadCount: Int
        ) {
            self.candidates = candidates
            self.orientation = orientation
            self.headerReadCount = headerReadCount
        }
    }

    nonisolated internal final class TIFFStreamReader {
        let handle: FileHandle
        private(set) var initialBuffer: Data
        private var targetedBuffer: (offset: UInt64, data: Data)? = nil
        private(set) var readCount: Int

        init(handle: FileHandle, upfrontBufferSize: Int = 131_072) throws {
            self.handle = handle
            let buffer = try handle.read(upToCount: upfrontBufferSize) ?? Data()
            self.initialBuffer = buffer
            self.readCount = buffer.isEmpty ? 0 : 1
        }

        init(handle: FileHandle, initialBuffer: Data) {
            self.handle = handle
            self.initialBuffer = initialBuffer
            self.readCount = initialBuffer.isEmpty ? 0 : 1
        }

        func directory(at offset: Int, little: Bool) -> PreviewDirectory? {
            guard let prefix = readBytes(at: UInt64(offset), length: 2),
                  let count = prefix.word(0, little), (1..<1000).contains(count),
                  let table = readBytes(at: UInt64(offset), length: 2 + count * 12 + 4)
                    ?? readBytes(at: UInt64(offset), length: 2 + count * 12) else { return nil }
            return PreviewDirectory(table, at: 0, little: little)
        }

        /// Manufacturer offsets are relative to the note or its nested TIFF.
        /// Only visit small PreviewIFDs when building a Grid thumbnail.
        func makerPreview(at offset: Int, includeSmall: Bool) -> (offset: Int, length: Int)? {
            guard let header = readBytes(at: UInt64(offset), length: 18) else { return nil }
            if header.starts(with: "OLYMPUS".utf8),
               let little = header.littleEndianMarker(at: 8),
               let preview = PreviewDirectory.olympusPreview(directory: {
                   directory(at: offset + $0, little: little)
               }) {
                return (offset + preview.offset, preview.length)
            }
            guard includeSmall else { return nil }
            if header.starts(with: "PENTAX ".utf8), let little = header.littleEndianMarker(at: 8),
               let maker = directory(at: offset + 10, little: little),
               let start = maker[4], let length = maker[3] {
                return (offset + start, length)
            }
            if header.starts(with: "Nikon".utf8), let little = header.littleEndianMarker(at: 10),
               let first = header.long(14, little),
               let maker = directory(at: offset + 10 + first, little: little),
               let preview = maker[0x11],
               let info = directory(at: offset + 10 + preview, little: little),
               let start = info[0x201], let length = info[0x202] {
                return (offset + 10 + start, length)
            }
            return nil
        }

        func extendHeader(to count: Int) {
            guard count > initialBuffer.count,
                  let rest = readBytes(at: UInt64(initialBuffer.count), length: count - initialBuffer.count) else { return }
            initialBuffer.append(rest)
        }

        func isInInitialBuffer(at offset: UInt64, length: Int) -> Bool {
            length > 0 && length <= initialBuffer.count && offset <= UInt64(initialBuffer.count - length)
        }

        /// Reads `length` bytes starting at `offset`.
        /// 1. Slices in-memory `initialBuffer` if `offset + length <= initialBuffer.count` (0 syscalls).
        /// 2. Reuses `targetedBuffer` if fully contained in previous targeted read (0 syscalls).
        /// 3. Otherwise executes a single targeted range-read of bounded size (1 syscall).
        func readBytes(at offset: UInt64, length: Int) -> Data? {
            guard length > 0, offset <= UInt64.max - UInt64(length) else { return Data() }
            let endOffset = offset + UInt64(length)

            // 1. In-RAM upfront buffer
            if isInInitialBuffer(at: offset, length: length) {
                return initialBuffer.subdata(in: Int(offset)..<Int(endOffset))
            }

            // 2. Cached targeted bounded range-read
            if let targeted = targetedBuffer,
               offset >= targeted.offset,
               endOffset <= targeted.offset + UInt64(targeted.data.count) {
                let start = Int(offset - targeted.offset)
                return targeted.data.subdata(in: start..<start + length)
            }

            // 3. Out-of-bounds targeted bounded range-read
            do {
                try handle.seek(toOffset: offset)
                let fetchSize = max(length, 4096)
                guard let chunk = try handle.read(upToCount: fetchSize), chunk.count >= length else {
                    return nil
                }
                readCount += 1
                targetedBuffer = (offset: offset, data: chunk)
                return chunk.subdata(in: 0..<length)
            } catch {
                return nil
            }
        }

        /// Reads the JPEG preview payload at `offset` for `length` bytes.
        /// If contained within `initialBuffer`, extracts in-RAM with 0 syscalls.
        /// Otherwise performs a single targeted range-read for the exact payload.
        func readPayload(at offset: UInt64, length: Int) -> Data? {
            guard length > 0, offset <= UInt64.max - UInt64(length) else { return nil }
            let endOffset = offset + UInt64(length)
            if isInInitialBuffer(at: offset, length: length) {
                return initialBuffer.subdata(in: Int(offset)..<Int(endOffset))
            }
            do {
                try handle.seek(toOffset: offset)
                return try handle.read(upToCount: length)
            } catch {
                return nil
            }
        }
    }

    // MARK: - Helpers

    private static func jpegHasExplicitOrientation(data: Data) -> Bool {
        autoreleasepool {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] else {
                return false
            }
            if let num = props[kCGImagePropertyOrientation] as? NSNumber,
               CGImagePropertyOrientation(rawValue: num.uint32Value) != nil {
                return true
            }
            if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
               let num = tiff[kCGImagePropertyTIFFOrientation] as? NSNumber,
               CGImagePropertyOrientation(rawValue: num.uint32Value) != nil {
                return true
            }
            return false
        }
    }

    private static func jpegPixelMaxDimension(data: Data) -> Int? {
        autoreleasepool {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any] else {
                return nil
            }
            let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            let maxDim = max(width, height)
            return maxDim > 0 ? maxDim : nil
        }
    }

    static func decodeJPEG(
        data: Data,
        maxPixelSize: Int,
        fallbackOrientation: CGImagePropertyOrientation? = nil
    ) -> RAWPreviewExtraction? {
        autoreleasepool {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            let options: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
                return nil
            }
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }

            // Check if data had its own orientation
            var hasOwnOrientation = false
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [CFString: Any],
               let num = props[kCGImagePropertyOrientation] as? NSNumber,
               let ori = CGImagePropertyOrientation(rawValue: num.uint32Value),
               ori != .up {
                hasOwnOrientation = true
            }

            let finalImage: CGImage
            if !hasOwnOrientation, let fallbackOrientation, fallbackOrientation != .up {
                finalImage = PreviewLoader.applyOrientation(cgImage: thumbnail, orientation: fallbackOrientation)
            } else {
                finalImage = thumbnail
            }

            let outJPEGData: Data
            if !hasOwnOrientation, let fallbackOrientation, fallbackOrientation != .up {
                outJPEGData = PreviewLoader.encodeToJPEG(cgImage: finalImage) ?? data
            } else if maxPixelSize <= 1024 && data.count > 100_000 {
                outJPEGData = PreviewLoader.encodeToJPEG(cgImage: finalImage) ?? data
            } else {
                outJPEGData = data
            }

            var extraction = RAWPreviewExtraction(cgImage: finalImage, jpegData: outJPEGData)
            if maxPixelSize <= EmbeddedJPEG.gridEdge, let edge = jpegPixelMaxDimension(data: data),
               edge >= EmbeddedJPEG.intermediateEdge {
                extraction.embedded = EmbeddedJPEG(data: data, edge: edge, orientation: hasOwnOrientation ? nil : fallbackOrientation)
            }
            return extraction
        }
    }
}
