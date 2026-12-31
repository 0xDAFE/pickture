import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import Pickture

@Suite("RAW Preview Extraction Tests")
struct RAWPreviewExtractionTests {

    // Optional local-only fixtures in PicktureTests/Fixtures/RAW (gitignored — do not commit).
    // Original download locations on Photography Blog:
    // - sony_a7r_iii_24.arw: https://img.photographyblog.com/reviews/sony_a7r_iii/photos/sony_a7r_iii_24.arw
    // - sony_a7r_iii_24.jpg: https://img.photographyblog.com/reviews/sony_a7r_iii/photos/sony_a7r_iii_24.jpg
    // - olympus_om_d_e_m1_mark_ii_85.orf: https://img.photographyblog.com/reviews/olympus_om_d_e_m1_mark_ii/photos/olympus_om_d_e_m1_mark_ii_85.orf
    // - olympus_om_d_e_m1_mark_ii_85.jpg: https://img.photographyblog.com/reviews/olympus_om_d_e_m1_mark_ii/photos/olympus_om_d_e_m1_mark_ii_85.jpg
    // - fujifilm_x100v_03.raf: https://img.photographyblog.com/reviews/fujifilm_x100v/sample_images/fujifilm_x100v_03.raf
    // - fujifilm_x100v_03.jpg: https://img.photographyblog.com/reviews/fujifilm_x100v/sample_images/fujifilm_x100v_03.jpg
    // - canon_eos_r5_mark_ii_01.cr3: https://img.photographyblog.com/reviews/canon_eos_r5_mark_ii/sample_images/canon_eos_r5_mark_ii_01.cr3
    // - nikon_z6_iii_02.nef: https://img.photographyblog.com/reviews/nikon_z6_iii/sample_images/nikon_z6_iii_02.nef
    private func findFixturesRAWDir() -> URL? {
        let dir = URL(fileURLWithPath: #filePath)
            .resolvingSymlinksInPath()
            .deletingLastPathComponent() // PicktureTests
            .appendingPathComponent("Fixtures/RAW", isDirectory: true)
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }


    @Test("Full RAW extraction for vertical RAW preserves opaque alphaInfo without AlphaLast")
    func fullRAWExtractionPreservesOpaqueAlphaInfo() async throws {
        guard let dir = findFixturesRAWDir() else { return }
        let orfURL = dir.appendingPathComponent("olympus_om_d_e_m1_mark_ii_85.orf")
        guard FileManager.default.fileExists(atPath: orfURL.path) else { return }

        let result = try #require(try PreviewLoader.extractFullRAW(from: orfURL))
        #expect(result.image.height > result.image.width)
        #expect(!result.image.hasAlpha)
        #expect(result.data?.isEmpty == false)
    }

    @Test("applyOrientation preserves opacity for opaque images and transparency for images with alpha")
    func applyOrientationPreservesAlphaModes() {
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        // 1. Opaque image with noneSkipLast
        let opaqueCtx = CGContext(
            data: nil,
            width: 10,
            height: 20,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let opaqueImage = opaqueCtx.makeImage()!
        let rotatedOpaque = PreviewLoader.applyOrientation(cgImage: opaqueImage, orientation: .right)
        #expect(rotatedOpaque.width == 20)
        #expect(rotatedOpaque.height == 10)
        #expect(rotatedOpaque.alphaInfo == .noneSkipLast || rotatedOpaque.alphaInfo == .none)

        // 2. Transparent image with premultipliedLast
        let alphaCtx = CGContext(
            data: nil,
            width: 10,
            height: 20,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let alphaImage = alphaCtx.makeImage()!
        let rotatedAlpha = PreviewLoader.applyOrientation(cgImage: alphaImage, orientation: .right)
        #expect(rotatedAlpha.width == 20)
        #expect(rotatedAlpha.height == 10)
        #expect(rotatedAlpha.alphaInfo == .premultipliedLast)
    }

    @Test("Extracts high-resolution embedded preview from Sony .ARW via byte-range read")
    func extractSonyARWPreview() async throws {
        guard let dir = findFixturesRAWDir() else { return }
        let arwURL = dir.appendingPathComponent("sony_a7r_iii_24.arw")
        guard FileManager.default.fileExists(atPath: arwURL.path) else { return }

        let result = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: arwURL, maxPixelSize: 4096))
        let maxDim = max(result.cgImage.width, result.cgImage.height)
        #expect(maxDim >= 1600)
        #expect(result.jpegData.count > 400_000)
        // sony_a7r_iii_24.arw is a landscape capture (orientation 1)
        #expect(result.cgImage.width > result.cgImage.height)
        let decodedCached = try #require(PreviewLoader.decodeCGImage(from: result.jpegData))
        #expect(decodedCached.width > decodedCached.height)
    }

    @Test("Extracts embedded preview from Canon .CR3 via ISOBMFF box parsing")
    func extractCanonCR3Preview() async throws {
        guard let dir = findFixturesRAWDir() else { return }
        let cr3URL = dir.appendingPathComponent("canon_eos_r5_mark_ii_01.cr3")
        guard FileManager.default.fileExists(atPath: cr3URL.path) else { return }

        let result = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: cr3URL, maxPixelSize: 4096))
        let maxDim = max(result.cgImage.width, result.cgImage.height)
        #expect(maxDim >= 1600)
        #expect(result.jpegData.count > 200_000)
        // canon_eos_r5_mark_ii_01.cr3 is a portrait capture (orientation 8)
        #expect(result.cgImage.height > result.cgImage.width)
        let decodedCached = try #require(PreviewLoader.decodeCGImage(from: result.jpegData))
        #expect(decodedCached.height > decodedCached.width)
    }

    @Test("Extracts high-resolution embedded preview from Fujifilm .RAF via header table")
    func extractFujifilmRAFPreview() async throws {
        guard let dir = findFixturesRAWDir() else { return }
        let rafURL = dir.appendingPathComponent("fujifilm_x100v_03.raf")
        guard FileManager.default.fileExists(atPath: rafURL.path) else { return }

        let result = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: rafURL, maxPixelSize: 4096))
        let maxDim = max(result.cgImage.width, result.cgImage.height)
        #expect(maxDim >= 4000)
        #expect(result.jpegData.count > 3_500_000)
        // fujifilm_x100v_03.raf is a landscape capture (orientation 1)
        #expect(result.cgImage.width > result.cgImage.height)
        let decodedCached = try #require(PreviewLoader.decodeCGImage(from: result.jpegData))
        #expect(decodedCached.width > decodedCached.height)
    }

    @Test("Extracts embedded preview from Nikon .NEF via SubIFD parsing")
    func extractNikonNEFPreview() async throws {
        guard let dir = findFixturesRAWDir() else { return }
        let nefURL = dir.appendingPathComponent("nikon_z6_iii_02.nef")
        guard FileManager.default.fileExists(atPath: nefURL.path) else { return }

        let result = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: nefURL, maxPixelSize: 4096))
        let maxDim = max(result.cgImage.width, result.cgImage.height)
        #expect(maxDim >= 4000)
        #expect(result.jpegData.count > 1_000_000)
        // nikon_z6_iii_02.nef is a landscape capture (orientation 1)
        #expect(result.cgImage.width > result.cgImage.height)
        let decodedCached = try #require(PreviewLoader.decodeCGImage(from: result.jpegData))
        #expect(decodedCached.width > decodedCached.height)
    }

    @Test("Extracts embedded preview from Olympus .ORF via MakerNote CameraSettingsIFD")
    func extractOlympusORFPreview() async throws {
        guard let dir = findFixturesRAWDir() else { return }
        let orfURL = dir.appendingPathComponent("olympus_om_d_e_m1_mark_ii_85.orf")
        guard FileManager.default.fileExists(atPath: orfURL.path) else { return }

        let result = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: orfURL, maxPixelSize: 4096))
        let maxDim = max(result.cgImage.width, result.cgImage.height)
        #expect(maxDim >= 3000)
        #expect(result.jpegData.count > 500_000)
        // olympus_om_d_e_m1_mark_ii_85.orf is a portrait capture (orientation 8)
        #expect(result.cgImage.height > result.cgImage.width)
        let decodedCached = try #require(PreviewLoader.decodeCGImage(from: result.jpegData))
        #expect(decodedCached.height > decodedCached.width)
    }

    @Test("Thumbnail extraction for vertical RAW generates compact, oriented JPEG data")
    func thumbnailExtractionProducesCompactOrientedData() async throws {
        guard let dir = findFixturesRAWDir() else { return }
        let orfURL = dir.appendingPathComponent("olympus_om_d_e_m1_mark_ii_85.orf")
        guard FileManager.default.fileExists(atPath: orfURL.path) else { return }

        let result = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: orfURL, maxPixelSize: 360))
        let maxDim = max(result.cgImage.width, result.cgImage.height)
        #expect(maxDim <= 360)
        #expect(result.cgImage.height > result.cgImage.width)
        #expect(result.jpegData.count < 100_000) // Compact thumbnail, not full-size raw slice
        let decoded = try #require(PreviewLoader.decodeCGImage(from: result.jpegData))
        #expect(decoded.height > decoded.width)
    }

    private func makeStandaloneRAWMediaItem(fileURL: URL) -> MediaItem {
        let file = MediaFile(url: fileURL, formatKind: .raw)
        return MediaItem(
            id: file.id,
            baseName: file.baseName,
            directoryURL: fileURL.deletingLastPathComponent(),
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: file,
            mediaPair: nil,
            sidecarURL: nil
        )
    }

    @Test("Moving forward and backward through vertical RAW photos retains portrait orientation across cache round-trip")
    func movingForwardAndBackwardRetainsPortraitOrientation() async throws {
        guard let dir = findFixturesRAWDir() else { return }
        let orfURL = dir.appendingPathComponent("olympus_om_d_e_m1_mark_ii_85.orf")
        guard FileManager.default.fileExists(atPath: orfURL.path) else { return }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        DecodedImageCache.shared.clear()
        let pipeline = await MediaPipeline(cacheDirectoryURL: tempDir)

        let item = makeStandaloneRAWMediaItem(fileURL: orfURL)

        // 1. Moving forward: loadPreviewImage for the first time
        let forwardImage = try #require(await pipeline.loadPreviewImage(for: item, previewSource: .preferRAW, maxPixelSize: 2048))
        #expect(forwardImage.height > forwardImage.width)
        #expect(forwardImage.aspectRatio < 1.0)

        // Simulate moving to another item and memory pressure / cache round-trip by evicting DecodedImageCache
        DecodedImageCache.shared.clear()

        // 2. Moving back one item: loadPreviewImage should read from disk cache and NOT revert to horizontal
        let backwardImage = try #require(await pipeline.loadPreviewImage(for: item, previewSource: .preferRAW, maxPixelSize: 2048))
        #expect(backwardImage.height > backwardImage.width)
        #expect(backwardImage.aspectRatio < 1.0)
    }

    @Test("Filmstrip and grid view thumbnail previews for vertical RAW photos show portrait aspect ratio")
    func filmstripAndGridThumbnailsShowPortraitOrientation() async throws {
        guard let dir = findFixturesRAWDir() else { return }
        let orfURL = dir.appendingPathComponent("olympus_om_d_e_m1_mark_ii_85.orf")
        guard FileManager.default.fileExists(atPath: orfURL.path) else { return }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        DecodedImageCache.shared.clear()
        let pipeline = await MediaPipeline(cacheDirectoryURL: tempDir)

        let item = makeStandaloneRAWMediaItem(fileURL: orfURL)

        // Grid view path: loadThumbnailImage
        let gridThumb = try #require(await pipeline.loadThumbnailImage(for: item, previewSource: .preferRAW, maxPixelSize: 360))
        #expect(gridThumb.height > gridThumb.width)
        #expect(gridThumb.aspectRatio < 1.0)

        // Filmstrip path: loadThumbnailData
        let thumbData = try #require(await pipeline.loadThumbnailData(for: item, previewSource: .preferRAW, maxPixelSize: 360))
        let filmstripThumb = try #require(PreviewLoader.decodeCGImage(from: thumbData))
        #expect(filmstripThumb.height > filmstripThumb.width)
        #expect(filmstripThumb.aspectRatio < 1.0)
    }

    // MARK: - Lean 128 KB Upfront Buffer & Targeted Range-Read Tests (Ticket 3 / Issue #60)

    private func makeValidJPEGData(width: Int = 200, height: Int = 100) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        for i in 0..<width {
            let r = CGFloat(i) / CGFloat(width)
            context.setFillColor(CGColor(red: r, green: 0.5, blue: 1.0 - r, alpha: 1.0))
            context.fill(CGRect(x: CGFloat(i), y: 0, width: 1, height: CGFloat(height)))
        }
        let cgImage = context.makeImage()!
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, cgImage, nil)
        CGImageDestinationFinalize(dest)
        return data as Data
    }

    private func writeUInt16LE(_ val: UInt16, to data: inout Data, at offset: Int) {
        data[offset] = UInt8(val & 0xFF)
        data[offset + 1] = UInt8((val >> 8) & 0xFF)
    }

    private func writeUInt32LE(_ val: UInt32, to data: inout Data, at offset: Int) {
        data[offset] = UInt8(val & 0xFF)
        data[offset + 1] = UInt8((val >> 8) & 0xFF)
        data[offset + 2] = UInt8((val >> 16) & 0xFF)
        data[offset + 3] = UInt8((val >> 24) & 0xFF)
    }

    @Test("A single JPEG DNG strip must be a reduced image, never sensor data")
    func dngPreviewStrip() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".dng")
        defer { try? FileManager.default.removeItem(at: url) }
        let jpeg = makeValidJPEGData(width: 1616, height: 1080)
        var data = Data(count: 512)
        data[0] = 0x49
        data[1] = 0x49
        writeUInt16LE(42, to: &data, at: 2)
        writeUInt32LE(8, to: &data, at: 4)
        let fields: [(UInt16, UInt32)] = [(0xfe, 1), (0x103, 7), (0x111, 512), (0x117, UInt32(jpeg.count)), (0x112, 8)]
        writeUInt16LE(UInt16(fields.count), to: &data, at: 8)
        for (index, field) in fields.enumerated() {
            let start = 10 + index * 12
            writeUInt16LE(field.0, to: &data, at: start)
            writeUInt16LE(4, to: &data, at: start + 2)
            writeUInt32LE(1, to: &data, at: start + 4)
            writeUInt32LE(field.1, to: &data, at: start + 8)
        }
        data.append(jpeg)
        try data.write(to: url)
        let preview = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: url))
        #expect(preview.cgImage.width == 1080)
        #expect(preview.cgImage.height == 1616)
        writeUInt32LE(0, to: &data, at: 18)
        try data.write(to: url)
        #expect(await RAWPreviewExtractor.extractEmbeddedPreview(from: url) == nil)
    }

    @Test("Canon preview after a large metadata box is still accessible")
    func distantCanonPreview() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".cr3")
        defer { try? FileManager.default.removeItem(at: url) }
        func box(_ name: String, _ payload: Data) -> Data {
            var size = UInt32(payload.count + 8).bigEndian
            return withUnsafeBytes(of: &size) { Data($0) } + Data(name.utf8) + payload
        }
        var data = box("ftyp", Data("crx ".utf8))
        data.append(box("free", Data(count: 150_000)))
        let preview = box("PRVW", Data(count: 16) + makeValidJPEGData(width: 1620, height: 1080))
        data.append(box("uuid", Data(count: 16) + preview))
        try data.write(to: url)
        let image = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: url))
        #expect(image.cgImage.width == 1620)
    }

    private func createSyntheticInRAMTIFF(at fileURL: URL) throws {
        var data = Data(count: 65_536)
        let jpeg = makeValidJPEGData(width: 200, height: 100)

        // Header: "II", 42, IFD0 offset 8
        data[0] = 0x49
        data[1] = 0x49
        writeUInt16LE(42, to: &data, at: 2)
        writeUInt32LE(8, to: &data, at: 4)

        // IFD0 at 8: count = 3
        writeUInt16LE(3, to: &data, at: 8)

        // Entry 0: Orientation (0x0112), SHORT (3), count 1, val 6
        writeUInt16LE(0x0112, to: &data, at: 10)
        writeUInt16LE(3, to: &data, at: 12)
        writeUInt32LE(1, to: &data, at: 14)
        writeUInt32LE(6, to: &data, at: 18)

        // Entry 1: JPEGInterchangeFormat (0x0201), LONG (4), count 1, val 1024
        writeUInt16LE(0x0201, to: &data, at: 22)
        writeUInt16LE(4, to: &data, at: 24)
        writeUInt32LE(1, to: &data, at: 26)
        writeUInt32LE(1024, to: &data, at: 30)

        // Entry 2: JPEGInterchangeFormatLength (0x0202), LONG (4), count 1, val jpeg.count
        writeUInt16LE(0x0202, to: &data, at: 34)
        writeUInt16LE(4, to: &data, at: 36)
        writeUInt32LE(1, to: &data, at: 38)
        writeUInt32LE(UInt32(jpeg.count), to: &data, at: 42)

        // Next IFD: 0
        writeUInt32LE(0, to: &data, at: 46)

        // Insert JPEG payload at 1024
        data.replaceSubrange(1024..<(1024 + jpeg.count), with: jpeg)
        try data.write(to: fileURL)
    }

    private func createSyntheticOutOfBoundsTIFF(at fileURL: URL, subIFDOffset: UInt32 = 150_000) throws {
        var data = Data(count: 256_000)
        let jpeg = makeValidJPEGData(width: 200, height: 100)
        let jpegOffset: UInt32 = 180_000

        // Header: "II", 42, IFD0 offset 8
        data[0] = 0x49
        data[1] = 0x49
        writeUInt16LE(42, to: &data, at: 2)
        writeUInt32LE(8, to: &data, at: 4)

        // IFD0 at 8: count = 1
        writeUInt16LE(1, to: &data, at: 8)

        // Entry 0: SubIFDs (0x014A), LONG (4), count 1, val subIFDOffset (150,000 > 131,072)
        writeUInt16LE(0x014A, to: &data, at: 10)
        writeUInt16LE(4, to: &data, at: 12)
        writeUInt32LE(1, to: &data, at: 14)
        writeUInt32LE(subIFDOffset, to: &data, at: 18)

        // Next IFD: 0
        writeUInt32LE(0, to: &data, at: 22)

        // SubIFD table at subIFDOffset (150,000): count = 3
        let sOff = Int(subIFDOffset)
        writeUInt16LE(3, to: &data, at: sOff)

        // Entry 0: Orientation (0x0112), SHORT (3), count 1, val 8
        writeUInt16LE(0x0112, to: &data, at: sOff + 2)
        writeUInt16LE(3, to: &data, at: sOff + 4)
        writeUInt32LE(1, to: &data, at: sOff + 6)
        writeUInt32LE(8, to: &data, at: sOff + 10)

        // Entry 1: JPEGInterchangeFormat (0x0201), LONG (4), count 1, val jpegOffset (180,000)
        writeUInt16LE(0x0201, to: &data, at: sOff + 14)
        writeUInt16LE(4, to: &data, at: sOff + 16)
        writeUInt32LE(1, to: &data, at: sOff + 18)
        writeUInt32LE(jpegOffset, to: &data, at: sOff + 22)

        // Entry 2: JPEGInterchangeFormatLength (0x0202), LONG (4), count 1, val jpeg.count
        writeUInt16LE(0x0202, to: &data, at: sOff + 26)
        writeUInt16LE(4, to: &data, at: sOff + 28)
        writeUInt32LE(1, to: &data, at: sOff + 30)
        writeUInt32LE(UInt32(jpeg.count), to: &data, at: sOff + 34)

        // Next IFD: 0
        writeUInt32LE(0, to: &data, at: sOff + 38)

        // Insert JPEG payload at jpegOffset (180,000)
        data.replaceSubrange(Int(jpegOffset)..<(Int(jpegOffset) + jpeg.count), with: jpeg)
        try data.write(to: fileURL)
    }

    @Test("Sony filmstrip reads the IFD0 JPEG without following the distant sensor directory")
    func sonyPrimaryJPEG() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).arw")
        defer { try? FileManager.default.removeItem(at: url) }
        try createSyntheticInRAMTIFF(at: url)
        var data = try Data(contentsOf: url)
        let jpeg = makeValidJPEGData(width: 1616, height: 1080)
        // Follow the orientation and JPEG tags with a distant sensor SubIFD.
        writeUInt16LE(4, to: &data, at: 8)
        writeUInt32LE(151_714, to: &data, at: 30)
        writeUInt32LE(UInt32(jpeg.count), to: &data, at: 42)
        writeUInt16LE(0x014A, to: &data, at: 46)
        writeUInt16LE(4, to: &data, at: 48)
        writeUInt32LE(1, to: &data, at: 50)
        writeUInt32LE(150_152, to: &data, at: 54)
        data.append(Data(count: 151_714 - data.count))
        data.append(jpeg)
        try data.write(to: url)

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let reader = try RAWPreviewExtractor.TIFFStreamReader(handle: handle, upfrontBufferSize: 16 * 1024)
        let primary = try #require(RAWPreviewExtractor.parseTIFFHeader(
            reader: reader, fileSize: UInt64(data.count), primaryOnly: true
        ))
        #expect(primary.headerReadCount == 1)
        #expect(primary.candidates.first?.offset == 151_714)
        let result = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: url, maxPixelSize: 2048))
        #expect(result.cgImage.width == 1080)
        #expect(result.cgImage.height == 1616)
    }

    @Test("In-memory TIFF parsing within 128 KB buffer parses tags with 0 extra reads")
    func inMemoryParsingWithin128KBBufferWithoutExtraReads() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tiffURL = tempDir.appendingPathComponent("in_ram_test.dng")
        try createSyntheticInRAMTIFF(at: tiffURL)

        do {
            let handle = try FileHandle(forReadingFrom: tiffURL)
            defer { try? handle.close() }

            let reader = try RAWPreviewExtractor.TIFFStreamReader(handle: handle, upfrontBufferSize: 131_072)
            let parseResult = try #require(RAWPreviewExtractor.parseTIFFHeader(reader: reader, fileSize: 65_536))

            #expect(parseResult.headerReadCount == 1)
            #expect(parseResult.orientation == .right)
            #expect(parseResult.candidates.count == 1)
            #expect(parseResult.candidates[0].offset == 1024)
        }

        // Verify end-to-end extraction and orientation
        let extraction = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: tiffURL, maxPixelSize: 1024))
        #expect(extraction.cgImage.height > extraction.cgImage.width)
    }

    @Test("Fallback behavior when SubIFD is located beyond 128 KB boundary issues targeted bounded read without streaming gap")
    func fallbackBehaviorWhenIFDTableLocatedBeyond128KBBoundary() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tiffURL = tempDir.appendingPathComponent("out_of_bounds_test.arw")
        try createSyntheticOutOfBoundsTIFF(at: tiffURL, subIFDOffset: 150_000)

        do {
            let handle = try FileHandle(forReadingFrom: tiffURL)
            defer { try? handle.close() }

            let reader = try RAWPreviewExtractor.TIFFStreamReader(handle: handle, upfrontBufferSize: 131_072)
            let parseResult = try #require(RAWPreviewExtractor.parseTIFFHeader(reader: reader, fileSize: 256_000))

            // Exactly 2 reads: 1 upfront 128 KB read + 1 targeted bounded read at 150,000 for the SubIFD table
            #expect(parseResult.headerReadCount == 2)
            #expect(parseResult.orientation == .left)
            #expect(parseResult.candidates.count == 1)
            #expect(parseResult.candidates[0].offset == 180_000)
        }

        // Verify end-to-end extraction succeeds and preserves portrait orientation
        let extraction = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: tiffURL, maxPixelSize: 1024))
        #expect(extraction.cgImage.height > extraction.cgImage.width)
    }

    @Test("Real camera RAW TIFF header parsing executes at most 1–2 syscall round-trips")
    func realCameraTIFFHeaderParsingRoundTrips() throws {
        guard let dir = findFixturesRAWDir() else { return }

        // 1. Sony .ARW: IFD0 preview lives past 128 KB and SubIFD triggers targeted read (2 reads total)
        let arwURL = dir.appendingPathComponent("sony_a7r_iii_24.arw")
        if FileManager.default.fileExists(atPath: arwURL.path) {
            let handle = try FileHandle(forReadingFrom: arwURL)
            defer { try? handle.close() }
            let reader = try RAWPreviewExtractor.TIFFStreamReader(handle: handle, upfrontBufferSize: 131_072)
            let result = try #require(RAWPreviewExtractor.parseTIFFHeader(reader: reader, fileSize: 85_955_584))
            #expect(result.headerReadCount <= 2)
            #expect(result.orientation == .up) // Orientation 1
            #expect(result.candidates.contains { $0.offset == 151_714 && $0.length == 681_192 })
        }

        // 2. Nikon .NEF: SubIFD tables parsed with targeted read (at most 2 reads total)
        let nefURL = dir.appendingPathComponent("nikon_z6_iii_02.nef")
        if FileManager.default.fileExists(atPath: nefURL.path) {
            let handle = try FileHandle(forReadingFrom: nefURL)
            defer { try? handle.close() }
            let reader = try RAWPreviewExtractor.TIFFStreamReader(handle: handle, upfrontBufferSize: 131_072)
            let result = try #require(RAWPreviewExtractor.parseTIFFHeader(reader: reader, fileSize: 31_752_668))
            #expect(result.headerReadCount <= 2)
            #expect(result.orientation == .up) // Orientation 1
            #expect(result.candidates.contains { $0.offset == 1_175_552 && $0.length == 3_139_695 })
            #expect(result.candidates.contains { $0.offset == 341_504 && $0.length == 833_907 })
        }

        // 3. Olympus .ORF: All IFD0, ExifIFD, MakerNote, and CameraSettingsIFD reside in upfront buffer (1 read total)
        let orfURL = dir.appendingPathComponent("olympus_om_d_e_m1_mark_ii_85.orf")
        if FileManager.default.fileExists(atPath: orfURL.path) {
            let handle = try FileHandle(forReadingFrom: orfURL)
            defer { try? handle.close() }
            let reader = try RAWPreviewExtractor.TIFFStreamReader(handle: handle, upfrontBufferSize: 131_072)
            let result = try #require(RAWPreviewExtractor.parseTIFFHeader(reader: reader, fileSize: 18_431_344))
            #expect(result.headerReadCount == 1) // In-RAM parsing with 0 additional syscalls
            #expect(result.orientation == .left) // Orientation 8
            #expect(result.candidates.contains { $0.offset == 52_224 && $0.length == 1_013_708 })
        }
    }
}

private final class SonyFixtureBundle {}
private let sonyCapture: URL? = {
    let local = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/RAW/sony_a7r_iii_24.arw")
    let url = Bundle(for: SonyFixtureBundle.self).url(forResource: "sony_a7r_iii_24", withExtension: "arw") ?? local
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
}()

private struct CameraFixture: Sendable {
    let url: URL
    let width: Int
    let height: Int
    let paired: Bool
}

private let cameraFixtures: [CameraFixture] = [
    ("sony_a7r_iii_24.arw", 1616, 1080),
    ("olympus_om_d_e_m1_mark_ii_85.orf", 1536, 2048),
    ("fujifilm_x100v_03.raf", 2048, 1365)
].flatMap { name, width, height -> [CameraFixture] in
    let local = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/RAW/\(name)")
    let url = Bundle(for: SonyFixtureBundle.self).url(forResource: name, withExtension: nil) ?? local
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    let jpeg = url.deletingPathExtension().appendingPathExtension("jpg")
    var cases = [CameraFixture(url: url, width: width, height: height, paired: false)]
    if FileManager.default.fileExists(atPath: jpeg.path) {
        cases.append(CameraFixture(url: url, width: width, height: height, paired: true))
    }
    return cases
}

extension RAWPreviewExtractionTests {
    @MainActor
    @Test("Network RAWs and pairs use the oriented camera JPEG on first display and disk reload",
          .enabled(if: !cameraFixtures.isEmpty, "Requires camera originals in Fixtures/RAW"))
    func networkCameraPreviews() async throws {
        for fixture in cameraFixtures {
            try await verifyCameraPreview(fixture)
        }
    }

    @MainActor
    @Test("Network standalone camera JPEGs use MPF HD or full decode instead of EXIF thumbnails",
          .enabled(if: !cameraFixtures.isEmpty, "Requires camera originals in Fixtures/RAW"))
    func networkStandaloneJPEGPreviews() async throws {
        let pairedFixtures = cameraFixtures.filter(\.paired)
        for fixture in pairedFixtures {
            let jpegURL = fixture.url.deletingPathExtension().appendingPathExtension("jpg")
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let jpg = root.appendingPathComponent(jpegURL.lastPathComponent)
            try FileManager.default.copyItem(at: jpegURL, to: jpg)
            let items = try MediaDiscovery.discoverItems(inSingleDirectory: root, rootURL: root)
            let item = try #require(items.first)
            try #require(item.isStandaloneJPEG)
            let cache = root.appendingPathComponent("cache")
            let pipeline = MediaPipeline(cacheDirectoryURL: cache, decodedCache: DecodedImageCache())
            await pipeline.applyStorageVolumeProfile(.networkShare)
            let grid = try #require(await pipeline.loadThumbnailImage(for: item, previewSource: .preferRaster))
            #expect((1...360).contains(max(grid.width, grid.height)))
            let temporary = await pipeline.intermediatePreview(for: item, previewSource: .automatic)
            switch fixture.url.pathExtension.lowercased() {
            case "orf":
                #expect(temporary?.width == 768)
                #expect(temporary?.height == 1024)
            case "raf":
                #expect(temporary?.width == 640)
                #expect(temporary?.height == 428)
            default:
                #expect(temporary == nil)
            }
            #expect(await pipeline.cachedPreviewImage(for: item, previewSource: .automatic) == nil)
            let first = try #require(await pipeline.loadPreviewImage(for: item, previewSource: .automatic))
            #expect(first.width == fixture.width)
            #expect(first.height == fixture.height)
            let raster = try #require(await pipeline.loadPreviewImage(for: item, previewSource: .preferRaster))
            #expect(max(raster.width, raster.height) == 2048)
            #expect((raster.height > raster.width) == (fixture.height > fixture.width))
            await pipeline.flushIndexImmediately()
            try FileManager.default.removeItem(at: jpg)
            let reopened = MediaPipeline(cacheDirectoryURL: cache, decodedCache: DecodedImageCache())
            await reopened.applyStorageVolumeProfile(.networkShare)
            let disk = try #require(await reopened.loadPreviewImage(for: item, previewSource: .automatic))
            #expect(disk.width == fixture.width)
            #expect(disk.height == fixture.height)
        }
    }

    @MainActor
    private func verifyCameraPreview(_ fixture: CameraFixture) async throws {
        let url = fixture.url
        let paired = fixture.paired
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = root.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: raw)
        let jpeg = raw.deletingPathExtension().appendingPathExtension("jpg")
        if paired {
            let original = url.deletingPathExtension().appendingPathExtension("jpg")
            try FileManager.default.copyItem(at: original, to: jpeg)
        }
        let items = try MediaDiscovery.discoverItems(inSingleDirectory: root, rootURL: root)
        let item = try #require(items.first)
        try #require(item.isMediaPair == paired)
        let cache = root.appendingPathComponent("cache")
        let pipeline = MediaPipeline(cacheDirectoryURL: cache, decodedCache: DecodedImageCache())
        await pipeline.applyStorageVolumeProfile(.networkShare)
        let source = pipeline.storageVolumeProfile.defaultPreviewSource
        let grid = try #require(await pipeline.loadThumbnailImage(for: item, previewSource: .preferRaster))
        #expect((1...360).contains(max(grid.width, grid.height)))
        if paired {
            let temporary = await pipeline.intermediatePreview(for: item, previewSource: source)
            switch url.pathExtension.lowercased() {
            case "orf":
                #expect(temporary?.width == 768)
                #expect(temporary?.height == 1024)
            case "raf":
                #expect(temporary?.width == 640)
                #expect(temporary?.height == 428)
            default:
                #expect(temporary == nil)
            }
            #expect(await pipeline.cachedPreviewImage(for: item, previewSource: source) == nil)
        }
        // A paired HD JPEG must work without opening the RAW. With only a RAW,
        // keep the camera preview already fetched to draw the Grid.
        let offline = !paired || url.pathExtension.lowercased() == "arw"
        if offline { try FileManager.default.removeItem(at: raw) }
        let first = try #require(await pipeline.loadPreviewImage(for: item, previewSource: source))
        #expect(first.width == fixture.width)
        #expect(first.height == fixture.height)
        if paired {
            let raster = try #require(await pipeline.loadPreviewImage(for: item, previewSource: .preferRaster))
            #expect(max(raster.width, raster.height) == 2048)
            #expect((raster.height > raster.width) == (fixture.height > fixture.width))
        }
        await pipeline.flushIndexImmediately()
        if !offline { try FileManager.default.removeItem(at: raw) }
        if paired { try FileManager.default.removeItem(at: jpeg) }
        let reopened = MediaPipeline(cacheDirectoryURL: cache, decodedCache: DecodedImageCache())
        await reopened.applyStorageVolumeProfile(.networkShare)
        let disk = try #require(await reopened.loadPreviewImage(for: item, previewSource: source))
        #expect(disk.width == fixture.width)
        #expect(disk.height == fixture.height)
    }

    // Optional local-only fixture in PicktureTests/Fixtures/RAW/sony_a7r_iii_24.arw
    // (landscape 42MP A7R III capture; gitignored — do not commit):
    // https://img.photographyblog.com/reviews/sony_a7r_iii/photos/sony_a7r_iii_24.arw
    // Run on iOS as well as Mac when bundled.
    @Test("Full RAW exceeds Sony’s embedded preview and survives a phone-sized cache budget",
          .enabled(if: sonyCapture != nil, "Requires Fixtures/RAW/sony_a7r_iii_24.arw"))
    func sonyFullResolution() async throws {
        let url = try #require(sonyCapture)
        let preview = try #require(await PreviewLoader.extractImageThumbnailAsync(from: url, maxPixelSize: 2048))
        let image = try #require(preview.image)
        let full = try #require(try await PreviewLoader.extractFullRAWAsync(from: url))
        #expect(full.image.width > image.width)
        #expect(full.image.bitsPerComponent >= 10)
        #expect(full.image.colorSpace?.name == CGColorSpace.displayP3)
        #expect(full.image.width == 7952)
        #expect(full.image.height == 5304)
        let cache = DecodedImageCache(totalCostLimitBytes: 100 * 1024 * 1024)
        let key = "sony#fullraw#native"
        cache.setImage(full.image, forKey: key)
        // An inactive oversized image must not consume the display exception.
        #expect(cache.image(forKey: key) == nil)
        let data = try #require(full.data)
        let disk = try #require(try await ImageDecoderActor.shared.decodeCachedFullRAW(data, cache: cache))
        #expect(disk.image.width == full.image.width)
        #expect(disk.image.height == full.image.height)
        #expect(disk.image.bitsPerComponent >= 10)
        #expect(disk.image.colorSpace?.name == CGColorSpace.displayP3)
    }

    @MainActor
    @Test("Full RAW stays selected on a cold Sony load and after reloading from disk",
          .enabled(if: sonyCapture != nil, "Requires Fixtures/RAW/sony_a7r_iii_24.arw"))
    func sonyFirstLoad() async throws {
        let url = try #require(sonyCapture)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.copyItem(at: url, to: root.appendingPathComponent("sony.ARW"))
        let cache = DecodedImageCache()
        let session = CullingSession(storageRootURL: root.appendingPathComponent(".store"), decodedCache: cache)
        try session.openFolder(at: root)
        let item = try #require(session.items.first)
        session.selectedItemID = item.id
        session.setViewMode(.filmstrip)
        _ = try #require(await session.loadPreviewImage(for: item))
        let pipeline = session.mediaPipeline
        let key = pipeline.fullRAWCacheKey(for: item)
        #expect(await pipeline.cache.contains(key: key) == false)
        #expect(await session.loadFullRAW(for: item)?.width == 7952)
        #expect(session.previewRepresentation(for: item) == .fullRAW)
        for _ in 0..<100 {
            if await pipeline.cache.contains(key: key) { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(await pipeline.cache.contains(key: key))
        #expect(session.previewRepresentation(for: item) == .fullRAW)
        cache.handleMemoryPressure()
        #expect(session.previewRepresentation(for: item) == .fullRAW)
        session.setViewMode(.grid)
        #expect(session.inMemoryFullRAWImage(for: item) == nil)
        try FileManager.default.removeItem(at: root.appendingPathComponent("sony.ARW"))
        session.setViewMode(.filmstrip)
        #expect(await session.loadFullRAW(for: item)?.width == 7952)
        #expect(session.previewRepresentation(for: item) == .fullRAW)
    }

    @Test("CameraJPEG.removingBlackBars crops letterboxed 3:2 thumbnails in both orientations and preserves unletterboxed images")
    func removingBlackBarsSynthetic() throws {
        func makeLetterboxed(width: Int, height: Int, barX: Int, barY: Int) throws -> CGImage {
            let cs = CGColorSpaceCreateDeviceRGB()
            let ctx = try #require(CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.setFillColor(red: 0.9, green: 0.6, blue: 0.2, alpha: 1)
            ctx.fill(CGRect(x: barX, y: barY, width: width - 2 * barX, height: height - 2 * barY))
            return try #require(ctx.makeImage())
        }

        // Landscape 160x120 with 7px black bars top/bottom (Sony A7R III 7952x5304 ratio -> ceil(6.64) = 7)
        let landscape = try makeLetterboxed(width: 160, height: 120, barX: 0, barY: 7)
        let croppedLand = CameraJPEG.removingBlackBars(landscape, aspectRatio: 7952.0 / 5304.0)
        #expect(croppedLand.width == 160)
        #expect(croppedLand.height == 106)
        #expect(maxEdgeLuminance(croppedLand, edge: .top) > 20)
        #expect(maxEdgeLuminance(croppedLand, edge: .bottom) > 20)

        // Portrait 120x160 with 7px black bars left/right, tested with both landscape and portrait ratios
        let portrait = try makeLetterboxed(width: 120, height: 160, barX: 7, barY: 0)
        for ratio in [CGFloat(7952.0 / 5304.0), CGFloat(5304.0 / 7952.0)] {
            let croppedPort = CameraJPEG.removingBlackBars(portrait, aspectRatio: ratio)
            #expect(croppedPort.width == 106)
            #expect(croppedPort.height == 160)
            #expect(maxEdgeLuminance(croppedPort, edge: .left) > 20)
            #expect(maxEdgeLuminance(croppedPort, edge: .right) > 20)
        }

        // Unletterboxed 160x120 (bright edges) must not be cropped even when ratio differs
        let fullBright = try makeLetterboxed(width: 160, height: 120, barX: 0, barY: 0)
        let unchangedBright = CameraJPEG.removingBlackBars(fullBright, aspectRatio: 1.5)
        #expect(unchangedBright.width == 160)
        #expect(unchangedBright.height == 120)

        // Native 4:3 image must remain untouched
        let unchanged43 = CameraJPEG.removingBlackBars(landscape, aspectRatio: 4.0 / 3.0)
        #expect(unchanged43.width == 160)
        #expect(unchanged43.height == 120)
    }

    @Test("Letterboxed EXIF thumbnails are cropped and re-encoded via both CameraJPEG.grid and PreviewLoader")
    func letterboxedEXIFThumbnailFixtures() async throws {
        guard let dir = findFixturesRAWDir() else { return }

        let sonyJPG = dir.appendingPathComponent("sony_a7r_iii_24.jpg")
        if FileManager.default.fileExists(atPath: sonyJPG.path) {
            let camera = try #require(CameraJPEG.scan(sonyJPG, isCancelled: { false }))
            let smbResult = try #require(await camera.grid(limit: 360))
            let smbImage = try #require(smbResult.image)
            #expect(smbImage.width == 160)
            #expect(smbImage.height == 106)
            #expect(maxEdgeLuminance(smbImage, edge: .top) > 20)
            #expect(maxEdgeLuminance(smbImage, edge: .bottom) > 20)
            // Persisted JPEG bytes must match the cropped image rather than raw EXIF thumbnail bytes
            let persisted = try #require(PreviewLoader.decodeCGImage(from: smbResult.jpegData))
            #expect(persisted.width == 160)
            #expect(persisted.height == 106)

            let localResult = try #require(PreviewLoader.extractImageThumbnail(from: sonyJPG, maxPixelSize: 360))
            let localImage = try #require(localResult.image)
            #expect(localImage.width == 160)
            #expect(localImage.height == 106)
            #expect(maxEdgeLuminance(localImage, edge: .top) > 20)
            #expect(maxEdgeLuminance(localImage, edge: .bottom) > 20)
        }

        let olympusJPG = dir.appendingPathComponent("olympus_om_d_e_m1_mark_ii_85.jpg")
        if FileManager.default.fileExists(atPath: olympusJPG.path) {
            let camera = try #require(CameraJPEG.scan(olympusJPG, isCancelled: { false }))
            let smbImage = try #require(await camera.grid(limit: 360)?.image)
            #expect(smbImage.width == 120)
            #expect(smbImage.height == 160)

            let localImage = try #require(PreviewLoader.extractImageThumbnail(from: olympusJPG, maxPixelSize: 360)?.image)
            #expect(localImage.width == 120)
            #expect(localImage.height == 160)
        }
    }

    @MainActor
    @Test("Thumbnail cache keys are bumped to v2 without invalidating preview cache keys")
    func thumbnailCacheKeyBumpedSeparatelyFromPreviews() {
        let root = URL(fileURLWithPath: "/tmp/cache-key-test")
        let raw = MediaFile(url: root.appendingPathComponent("DSC0001.ARW"), formatKind: .raw)
        let jpg = MediaFile(url: root.appendingPathComponent("DSC0001.JPG"), formatKind: .raster)
        let pair = MediaPair(rawFile: raw, rasterFile: jpg)
        let item = MediaItem(
            id: jpg.id,
            baseName: "DSC0001",
            directoryURL: root,
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: jpg,
            mediaPair: pair,
            sidecarURL: nil
        )
        let pipeline = MediaPipeline(cacheDirectoryURL: root.appendingPathComponent("cache"), decodedCache: DecodedImageCache())
        #expect(pipeline.thumbnailCacheKey(for: item, previewSource: .preferRaster).contains("#thumb-v2#"))
        #expect(pipeline.thumbnailCacheKey(for: item, previewSource: .automatic).contains("#camera-v2#"))
        #expect(!pipeline.previewCacheKey(for: item, previewSource: .preferRaster).contains("#thumb-v2#"))
        #expect(pipeline.previewCacheKey(for: item, previewSource: .automatic).contains("#camera-v1#"))
    }

    private enum ImageEdge { case top, bottom, left, right }

    private func maxEdgeLuminance(_ image: CGImage, edge: ImageEdge) -> Int {
        let w = image.width, h = image.height
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let ptr = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var maxLum = 0
        switch edge {
        case .top:
            for x in 0..<w { let i = x * 4; maxLum = max(maxLum, Int(ptr[i]), Int(ptr[i + 1]), Int(ptr[i + 2])) }
        case .bottom:
            for x in 0..<w { let i = ((h - 1) * w + x) * 4; maxLum = max(maxLum, Int(ptr[i]), Int(ptr[i + 1]), Int(ptr[i + 2])) }
        case .left:
            for y in 0..<h { let i = y * w * 4; maxLum = max(maxLum, Int(ptr[i]), Int(ptr[i + 1]), Int(ptr[i + 2])) }
        case .right:
            for y in 0..<h { let i = (y * w + (w - 1)) * 4; maxLum = max(maxLum, Int(ptr[i]), Int(ptr[i + 1]), Int(ptr[i + 2])) }
        }
        return maxLum
    }
}
