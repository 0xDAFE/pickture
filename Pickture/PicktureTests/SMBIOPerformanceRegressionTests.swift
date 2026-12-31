import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Pickture

@Suite("SMB & I/O Performance Regression Tests", .serialized)
struct SMBIOPerformanceRegressionTests {

    private func makeTemporaryDirectory() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("PicktureSMBIORegression-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func makeTestCGImage(width: Int, height: Int, r: CGFloat = 0.4, g: CGFloat = 0.6, b: CGFloat = 0.8) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func makeJPEGData(
        width: Int,
        height: Int,
        orientation: Int? = nil,
        cameraModel: String? = nil,
        lensModel: String? = nil
    ) -> Data {
        let image = makeTestCGImage(width: width, height: height)
        let data = NSMutableData()
        let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)!
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.8]
        if let orientation {
            props[kCGImagePropertyOrientation] = orientation
        }
        if let cameraModel {
            props[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFModel: cameraModel]
        }
        if let lensModel {
            props[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifLensModel: lensModel]
        }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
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

    private func writeUInt32BE(_ val: UInt32, to data: inout Data, at offset: Int) {
        data[offset] = UInt8((val >> 24) & 0xFF)
        data[offset + 1] = UInt8((val >> 16) & 0xFF)
        data[offset + 2] = UInt8((val >> 8) & 0xFF)
        data[offset + 3] = UInt8(val & 0xFF)
    }

    // MARK: - P0-1 & P0-4: BlockingIOExecutor & Off-MainActor Execution

    @Test("BlockingIOExecutor runs off @MainActor and honors pre-dispatch cancellation")
    @MainActor
    func blockingIOExecutorOffMainActorAndCancellation() async throws {
        let ranOnMainNonThrowing = await BlockingIOExecutor.run(qos: .userInitiated) {
            Thread.isMainThread
        }
        #expect(ranOnMainNonThrowing == false)

        let ranOnMainThrowing = try await BlockingIOExecutor.run(qos: .userInitiated) { () throws -> Bool in
            Thread.isMainThread
        }
        #expect(ranOnMainThrowing == false)

        // Pre-cancelled task must throw CancellationError from BlockingIOExecutor.run without executing work
        let cancelledTask = Task {
            try? await Task.sleep(nanoseconds: 50_000_000)
            return try await BlockingIOExecutor.run(qos: .userInitiated) { () throws -> Int in
                return 42
            }
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
    }

    @Test("MediaCache.storeData, StorageVolumeDetector.detectProfileAsync, and FolderAccessService async wrappers work off @MainActor")
    @MainActor
    func asyncStorageHelpersOffMainActor() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let profile = await StorageVolumeDetector.detectProfileAsync(for: root)
        #expect(profile != .networkShare)

        let accessService = FolderAccessService(storageRootURL: root.appendingPathComponent("store", isDirectory: true))
        let targetDir = root.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let (resolvedURL, recents) = try await accessService.beginAccessingAndRecordFolderAsync(at: targetDir)
        #expect(resolvedURL.standardizedFileURL == targetDir.standardizedFileURL)
        #expect(recents.count == 1)

        let (reopenedURL, _) = try await accessService.resolveAndAccessAsync(recentFolder: recents[0])
        #expect(reopenedURL.standardizedFileURL == targetDir.standardizedFileURL)
        accessService.stopAccessingCurrentFolder()

        let cache = MediaCache(cacheDirectoryURL: root.appendingPathComponent("cache", isDirectory: true))
        let payload = Data(repeating: 0xAB, count: 64 * 1024)
        await cache.storeData(payload, forKey: "main_actor_store_test")
        let loaded = await cache.readData(forKey: "main_actor_store_test")
        #expect(loaded == payload)
    }

    // MARK: - P0-1: Queue Concurrency Non-Serialization (< 180ms for 4x 100ms work)

    @Test("ThumbnailQueueActor runs 4 concurrent 100ms blocking operations in parallel (< 180ms)")
    func thumbnailQueueParallelismNonSerialized() async {
        let queue = ThumbnailQueueActor(maxConcurrentWorkers: 4)
        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await withTaskGroup(of: Int?.self) { group in
                for i in 0..<4 {
                    group.addTask {
                        await queue.enqueue(id: "thumb_\(i)") {
                            await BlockingIOExecutor.run(qos: .userInitiated) {
                                Thread.sleep(forTimeInterval: 0.1)
                                return i
                            }
                        }
                    }
                }
                for await _ in group {}
            }
        }
        #expect(elapsed < .milliseconds(180), "4x 100ms on 4 workers must run in parallel, took \(elapsed)")
    }

    @Test("HeavyDecodeLimiter runs 4 concurrent 100ms blocking operations in parallel (< 180ms)")
    func heavyDecodeLimiterParallelismNonSerialized() async {
        let limiter = HeavyDecodeLimiter(maxConcurrent: 4)
        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await withTaskGroup(of: Int?.self) { group in
                for i in 0..<4 {
                    group.addTask {
                        try? await limiter.withPermit {
                            await BlockingIOExecutor.run(qos: .userInitiated) {
                                Thread.sleep(forTimeInterval: 0.1)
                                return i
                            }
                        }
                    }
                }
                for await _ in group {}
            }
        }
        #expect(elapsed < .milliseconds(180), "4x 100ms on 4 permits must run in parallel, took \(elapsed)")
    }

    @Test("ThumbnailQueueActor stale task cancellation does not cancel a newer request with the same id")
    func thumbnailQueueTokenIsolatedCancellation() async {
        let queue = ThumbnailQueueActor(maxConcurrentWorkers: 1)
        let blockerStarted = AsyncSignal()
        let blockerRelease = AsyncSignal()

        let blocker = Task {
            await queue.enqueue(id: "blocker") {
                await blockerStarted.signal()
                await blockerRelease.wait()
                return 0
            }
        }
        await blockerStarted.wait()

        // First request for "same_id"
        let firstTask = Task {
            await queue.enqueue(id: "same_id") {
                return 1
            }
        }
        while await queue.pendingCount < 1 {
            await Task.yield()
        }

        // Second request supersedes "same_id"
        let secondTask = Task {
            await queue.enqueue(id: "same_id") {
                return 2
            }
        }
        let firstResult = await firstTask.value
        #expect(firstResult == nil)

        // Cancelling the already-superseded firstTask must not cancel secondTask
        firstTask.cancel()
        try? await Task.sleep(nanoseconds: 20_000_000)

        await blockerRelease.signal()
        _ = await blocker.value
        let secondResult = await secondTask.value
        #expect(secondResult == 2)
    }

    // MARK: - P0-2: No Deadlock on .networkShare (maxConcurrent=1) & Permit Count Preservation

    @Test("HeavyDecodeLimiter preserves activeCount when a queued waiter is cancelled")
    func heavyDecodeLimiterCancelPreservesActiveCount() async {
        let limiter = HeavyDecodeLimiter(maxConcurrent: 1)
        let holderStarted = AsyncSignal()
        let holderRelease = AsyncSignal()

        let holder = Task {
            try? await limiter.withPermit {
                await holderStarted.signal()
                await holderRelease.wait()
            }
        }
        await holderStarted.wait()
        #expect(await limiter.currentActiveCount == 1)

        let waiter = Task {
            try? await limiter.withPermit {
                return 99
            }
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        waiter.cancel()
        _ = await waiter.value

        // Active holder still owns permit 1/1
        #expect(await limiter.currentActiveCount == 1)

        await holderRelease.signal()
        await holder.value
        #expect(await limiter.currentActiveCount == 0)
    }

    @Test("MediaPipeline.loadPreviewImage does not deadlock on .networkShare (maxConcurrent=1) for video or fallback RAW (ADR-0005)")
    @MainActor
    func noDeadlockOnNetworkShareForVideoOrFallbackRAW() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let limiter = HeavyDecodeLimiter(maxConcurrent: 2)
        let pipeline = MediaPipeline(
            cacheDirectoryURL: root.appendingPathComponent("cache", isDirectory: true),
            heavyDecodeLimiter: limiter
        )
        await pipeline.applyStorageVolumeProfile(.networkShare, isHighSpeedLAN: false)
        #expect(await limiter.currentPermits == 1)

        // 1. Video item on .networkShare (maxConcurrent == 1) must finish without deadlocking
        let videoURL = root.appendingPathComponent("clip.mov")
        try Data("not-a-valid-video".utf8).write(to: videoURL)
        let videoFile = MediaFile(url: videoURL, formatKind: .video)
        let videoItem = MediaItem(
            id: videoFile.id,
            baseName: videoFile.baseName,
            directoryURL: root,
            relativeDirectoryPath: "",
            kind: .video,
            primaryFile: videoFile,
            mediaPair: nil,
            sidecarURL: nil
        )

        let videoClock = ContinuousClock()
        let videoElapsed = await videoClock.measure {
            _ = await pipeline.loadPreviewImage(for: videoItem, previewSource: .preferRaster, maxPixelSize: 2048)
        }
        #expect(videoElapsed < .seconds(2), "Video preview load deadlocked on .networkShare")
        #expect(await limiter.currentActiveCount == 0)

        // 2. RAW (.dng) with no embedded JPEG on .networkShare must obey ADR-0005 (no full demosaic fallback, no deadlock)
        let dngURL = root.appendingPathComponent("no_preview.dng")
        let img = makeTestCGImage(width: 640, height: 480)
        let tiffData = NSMutableData()
        let dest = CGImageDestinationCreateWithData(tiffData as CFMutableData, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
        try (tiffData as Data).write(to: dngURL)

        let networkExtract = await PreviewLoader.extractImageThumbnailAsync(
            from: dngURL,
            maxPixelSize: 360,
            allowFullDecodeFallback: false,
            useHeavyDecodeLimiter: false
        )
        #expect(networkExtract == nil, "ADR-0005: RAW without embedded JPEG must not run fullDecodeFallback on .networkShare")

        let localExtract = await PreviewLoader.extractImageThumbnailAsync(
            from: dngURL,
            maxPixelSize: 360,
            allowFullDecodeFallback: true,
            useHeavyDecodeLimiter: false
        )
        #expect(localExtract?.strategy == .fullDecodeFallback)

        let rawFile = MediaFile(url: dngURL, formatKind: .raw)
        let rawItem = MediaItem(
            id: rawFile.id,
            baseName: rawFile.baseName,
            directoryURL: root,
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: rawFile,
            mediaPair: nil,
            sidecarURL: nil
        )
        let constrained = MediaPipeline(
            cacheDirectoryURL: root.appendingPathComponent("local-cache"),
            decodedCache: DecodedImageCache(availableMemoryBytes: { 1024 })
        )
        #expect(await constrained.loadPreviewImage(for: rawItem, previewSource: .preferRAW) == nil)
        let rawPreview = await pipeline.loadPreviewImage(for: rawItem, previewSource: .preferRAW, maxPixelSize: 2048)
        #expect(rawPreview == nil)
        #expect(await limiter.currentActiveCount == 0)
    }

    // MARK: - P0-3 & P1-6: O(1) DirectoryListingCache & Fast 2,000-Item Pairing

    @Test("DirectoryListingCache provides O(1) lowercased lookup and MediaDiscovery pairs 2,000 files in < 50ms")
    func directoryListingCacheO1AndFastPairing() {
        let dir = URL(fileURLWithPath: "/tmp/pickture_o1_test_\(UUID().uuidString)")
        var urls: [URL] = []
        var files: [MediaFile] = []
        urls.reserveCapacity(2_000)
        files.reserveCapacity(2_000)

        for i in 0..<1_000 {
            let name = String(format: "DSC_%04d", i)
            let rawURL = dir.appendingPathComponent("\(name).ARW")
            let jpgURL = dir.appendingPathComponent("\(name).JPG")
            urls.append(rawURL)
            urls.append(jpgURL)
            files.append(MediaFile(url: rawURL, formatKind: .raw))
            files.append(MediaFile(url: jpgURL, formatKind: .raster))
        }

        let cache = DirectoryListingCache()
        cache.record(directoryURL: dir, contents: urls)

        let lookupClock = ContinuousClock()
        let lookupElapsed = lookupClock.measure {
            for i in 0..<1_000 {
                let name = String(format: "dsc_%04d.arw", i)
                #expect(cache.fileURL(namedLowercased: name, in: dir) != nil)
                let missing = String(format: "dsc_%04d.xmp", i)
                #expect(cache.fileURL(namedLowercased: missing, in: dir) == nil)
            }
        }
        #expect(lookupElapsed < .milliseconds(50), "2,000 O(1) DirectoryListingCache lookups took \(lookupElapsed)")

        let pairClock = ContinuousClock()
        var paired: [MediaItem] = []
        let pairElapsed = pairClock.measure {
            paired = MediaDiscovery.pairDirectoryMediaFiles(
                files,
                sidecarsByLowerBase: [:],
                directoryURL: dir,
                rootURL: dir
            )
        }
        #expect(paired.count == 1_000)
        #expect(pairElapsed < .milliseconds(50), "Pairing 2,000 files must complete in < 50ms, took \(pairElapsed)")
    }

    // MARK: - P1-1: RAWPreviewExtractor Small vs Large Embedded JPEG & Fuji RAF Orientation

    @Test("RAWPreviewExtractor picks smallest sufficient embedded JPEG for 360px thumbnails and largest for 2048px previews")
    func rawPreviewExtractorSelectsSizeAppropriateEmbeddedJPEG() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        // Small preview: 400x300 (4:3 aspect ratio ~1.333)
        // Large preview: 2400x1200 (2:1 aspect ratio ~2.0)
        let smallJPEG = makeJPEGData(width: 400, height: 300)
        let largeJPEG = makeJPEGData(width: 2400, height: 1200)
        #expect(largeJPEG.count > smallJPEG.count)

        let smallOffset: UInt32 = 4_096
        let largeOffset: UInt32 = 160_000
        let totalSize = Int(largeOffset) + largeJPEG.count + 1024
        var data = Data(count: totalSize)

        // TIFF Header: "II", 42, IFD0 at offset 8
        data[0] = 0x49
        data[1] = 0x49
        writeUInt16LE(42, to: &data, at: 2)
        writeUInt32LE(8, to: &data, at: 4)

        // IFD0 at 8: 2 entries (small JPEG), NextIFD at 128
        writeUInt16LE(2, to: &data, at: 8)
        // JPEGInterchangeFormat (0x0201) -> smallOffset
        writeUInt16LE(0x0201, to: &data, at: 10)
        writeUInt16LE(4, to: &data, at: 12)
        writeUInt32LE(1, to: &data, at: 14)
        writeUInt32LE(smallOffset, to: &data, at: 18)
        // JPEGInterchangeFormatLength (0x0202) -> smallJPEG.count
        writeUInt16LE(0x0202, to: &data, at: 22)
        writeUInt16LE(4, to: &data, at: 24)
        writeUInt32LE(1, to: &data, at: 26)
        writeUInt32LE(UInt32(smallJPEG.count), to: &data, at: 30)
        // NextIFD -> 128
        writeUInt32LE(128, to: &data, at: 34)

        // IFD1 at 128: 2 entries (large JPEG), NextIFD = 0
        writeUInt16LE(2, to: &data, at: 128)
        writeUInt16LE(0x0201, to: &data, at: 130)
        writeUInt16LE(4, to: &data, at: 132)
        writeUInt32LE(1, to: &data, at: 134)
        writeUInt32LE(largeOffset, to: &data, at: 138)
        writeUInt16LE(0x0202, to: &data, at: 142)
        writeUInt16LE(4, to: &data, at: 144)
        writeUInt32LE(1, to: &data, at: 146)
        writeUInt32LE(UInt32(largeJPEG.count), to: &data, at: 150)
        writeUInt32LE(0, to: &data, at: 154)

        data.replaceSubrange(Int(smallOffset)..<(Int(smallOffset) + smallJPEG.count), with: smallJPEG)
        data.replaceSubrange(Int(largeOffset)..<(Int(largeOffset) + largeJPEG.count), with: largeJPEG)

        let nefURL = root.appendingPathComponent("multi_preview.nef")
        try data.write(to: nefURL)

        // 1. Grid thumbnail (360px): must pick small 400x300 (aspect ~1.333)
        let thumbResult = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: nefURL, maxPixelSize: 360))
        #expect(abs(thumbResult.cgImage.aspectRatio - (4.0 / 3.0)) < 0.05)

        // 2. Full preview (2048px): must pick large 2400x1200 (aspect ~2.0)
        let previewResult = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: nefURL, maxPixelSize: 2048))
        #expect(abs(previewResult.cgImage.aspectRatio - 2.0) < 0.05)
        #expect(max(previewResult.cgImage.width, previewResult.cgImage.height) == 2048)

        // A metadata-heavy thumbnail can outweigh a higher-resolution JPEG.
        // Put the latter inside the upfront buffer and pad the thumbnail.
        let bufferedOffset = 70_000
        let paddedLength = largeJPEG.count + 1
        try #require(Int(smallOffset) + paddedLength < bufferedOffset)
        try #require(bufferedOffset + largeJPEG.count <= RAWPreviewExtractor.tiffInitialBufferSize)
        writeUInt32LE(UInt32(paddedLength), to: &data, at: 30)
        writeUInt32LE(UInt32(bufferedOffset), to: &data, at: 138)
        data.replaceSubrange(bufferedOffset..<(bufferedOffset + largeJPEG.count), with: largeJPEG)
        let arw = root.appendingPathComponent("padded.arw")
        try data.write(to: arw)
        let preview = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: arw, maxPixelSize: 2048))
        #expect(preview.cgImage.width == 2048)
    }

    private func makeRAF(embedding jpeg: Data) -> Data {
        let jpegOffset: UInt32 = 256
        var rafData = Data(count: Int(jpegOffset))
        let magic = Data("FUJIFILMCCD-RAW ".utf8)
        rafData.replaceSubrange(0..<magic.count, with: magic)
        writeUInt32BE(jpegOffset, to: &rafData, at: 84)
        writeUInt32BE(UInt32(jpeg.count), to: &rafData, at: 88)
        rafData.append(jpeg)
        return rafData
    }

    @Test("SMB pairs keep the cheap grid thumbnail, use the camera preview and fetch the actual raster on demand")
    @MainActor
    func networkPairPreviewQuality() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = root.appendingPathComponent("camera.raf")
        let jpeg = root.appendingPathComponent("camera.jpg")
        try makeRAF(embedding: makeJPEGData(width: 1616, height: 1080, orientation: 1)).write(to: raw)
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(
            bytes as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, makeTestCGImage(width: 3000, height: 2000),
                                   [kCGImageDestinationEmbedThumbnail: true] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        try (bytes as Data).write(to: jpeg)

        let session = CullingSession(storageRootURL: root.appendingPathComponent(".store"), decodedCache: DecodedImageCache())
        try session.openFolder(at: root)
        let item = try #require(session.items.first)
        try #require(item.isMediaPair)
        #expect(session.previewSource == .preferRaster)
        session.setStorageVolumeProfile(.networkShare)
        let pipeline = session.mediaPipeline
        await pipeline.applyStorageVolumeProfile(.networkShare)
        #expect(session.previewRepresentation(for: item) == .cameraPreview)
        #expect(session.thumbnailSource == .preferRaster)
        let grid = try #require(await session.loadThumbnailImage(for: item))
        #expect(grid.width < 360)

        // On a slow link a speculative read must not occupy the only
        // decode permit while the user navigates to another item.
        await pipeline.prefetchPreview(for: item, previewSource: session.previewSource)
        #expect(await session.cachedPreviewImage(for: item) == nil)
        session.setPreviewSource(.preferRAW)
        #expect(session.previewRepresentation(for: item) == .rawPreview)
        session.setPreviewSource(.automatic)

        // Simulate a persisted raster EXIF thumbnail from an earlier release.
        let oldKey = "\(jpeg.path)#pair-v2#preview#v3#preferRaster#2048"
        await pipeline.cache.storeData(makeJPEGData(width: 160, height: 120), forKey: oldKey)
        let offline = root.appendingPathComponent("offline")
        try FileManager.default.moveItem(at: raw, to: offline)
        #expect(await session.loadPreviewImage(for: item) == nil)
        #expect(await session.cachedPreviewImage(for: item) == nil)
        #expect(await pipeline.cachedPreviewImage(for: item, previewSource: .preferRaster) == nil)
        try FileManager.default.moveItem(at: offline, to: raw)
        let preview = try #require(await session.loadPreviewImage(for: item))
        #expect(preview.width == 1616)
        #expect(preview.height == 1080)
        #expect(session.inMemoryFullRAWImage(for: item) == nil)

        session.togglePreviewSource()
        #expect(session.previewRepresentation(for: item) == .raster)
        await pipeline.prefetchPreview(for: item, previewSource: session.previewSource)
        #expect(await session.cachedPreviewImage(for: item) == nil)
        let raster = try #require(await session.loadPreviewImageData(for: item))
        #expect(PreviewLoader.decodeCGImage(from: raster)?.width == 2048)
        session.togglePreviewSource()
        // The OS can evict either decoded image while the raster is open.
        await pipeline.flushIndexImmediately()
        #expect(await session.cachedPreviewImage(for: item)?.width == 1616)
        #expect(await session.cachedThumbnailImage(for: item)?.width == grid.width)
        session.setStorageVolumeProfile(.removableMedia)
        #expect(session.previewSource == .preferRaster)
        session.setPreviewSource(.preferRaster)
        session.setStorageVolumeProfile(.networkShare)
        #expect(session.previewSource == .preferRaster)
    }

    @Test("Cold Filmstrip defers network thumbnails through selection and source changes")
    @MainActor
    func filmstripDefersColdThumbnails() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let jpeg = makeJPEGData(width: 1620, height: 1080)
        let raw = makeRAF(embedding: jpeg)
        try raw.write(to: root.appendingPathComponent("first.raf"))
        try raw.write(to: root.appendingPathComponent("second.raf"))
        try jpeg.write(to: root.appendingPathComponent("second.jpg"))
        let session = CullingSession(storageRootURL: root.appendingPathComponent(".store"), decodedCache: DecodedImageCache())
        try session.openFolder(at: root)
        session.setStorageVolumeProfile(.networkShare)
        await session.mediaPipeline.applyStorageVolumeProfile(.networkShare)
        let first = try #require(session.items.first { !$0.isMediaPair })
        let second = try #require(session.items.first { $0.isMediaPair })
        session.selectedItemID = first.id
        session.setViewMode(.filmstrip)
        #expect(await session.loadThumbnailImage(for: first) == nil)
        #expect(await session.loadThumbnailImage(for: second) == nil)
        #expect(await session.loadFilmstripPreview(for: first)?.width == 1620)
        #expect(await session.loadThumbnailImage(for: first)?.width == 360)
        session.selectedItemID = second.id
        #expect(await session.loadThumbnailImage(for: first)?.width == 360)
        #expect(await session.loadThumbnailImage(for: second) == nil)
        #expect(await session.loadFilmstripPreview(for: second)?.width == 1620)
        session.togglePreviewSource()
        #expect(await session.loadThumbnailImage(for: second) == nil)
        #expect(await session.loadFilmstripPreview(for: second)?.width == 1620)
        #expect(await session.loadThumbnailImage(for: second)?.width == 360)
    }

    @Test("Automatic selects the HD entry after VGA and falls back to RAW on an invalid MPF range")
    @MainActor
    func multiplePairedJPEGPreviews() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = root.appendingPathComponent("capture.raf")
        let jpeg = root.appendingPathComponent("capture.jpg")
        try makeRAF(embedding: makeJPEGData(width: 1800, height: 1200, orientation: 1)).write(to: raw)
        let primary = makeJPEGData(width: 2400, height: 1600)
        let vga = makeJPEGData(width: 640, height: 424)
        let hd = makeJPEGData(width: 1620, height: 1080)
        // MP index TIFF with three 16-byte records beginning at offset 26.
        var index = Data(count: 74)
        index[0] = 0x49
        index[1] = 0x49
        writeUInt16LE(42, to: &index, at: 2)
        writeUInt32LE(8, to: &index, at: 4)
        writeUInt16LE(1, to: &index, at: 8)
        writeUInt16LE(0xb002, to: &index, at: 10)
        writeUInt16LE(7, to: &index, at: 12)
        writeUInt32LE(48, to: &index, at: 14)
        writeUInt32LE(26, to: &index, at: 18)
        let offset = UInt32(index.count + primary.count - 2)
        writeUInt32LE(0x010001, to: &index, at: 42)
        writeUInt32LE(UInt32(vga.count), to: &index, at: 46)
        writeUInt32LE(offset, to: &index, at: 50)
        writeUInt32LE(0x010002, to: &index, at: 58)
        writeUInt32LE(UInt32(hd.count), to: &index, at: 62)
        writeUInt32LE(offset + UInt32(vga.count), to: &index, at: 66)
        var bytes = Data([0xff, 0xd8, 0xff, 0xe2, 0, 80, 0x4d, 0x50, 0x46, 0])
        bytes.append(index)
        bytes.append(primary.dropFirst(2))
        bytes.append(vga)
        bytes.append(hd)
        try bytes.write(to: jpeg)
        let items = try MediaDiscovery.discoverItems(inSingleDirectory: root, rootURL: root)
        let item = try #require(items.first)
        let pipeline = MediaPipeline(cacheDirectoryURL: root.appendingPathComponent("cache"), decodedCache: DecodedImageCache())
        await pipeline.applyStorageVolumeProfile(.networkShare)
        #expect(await pipeline.loadPreviewImage(for: item, previewSource: .automatic)?.width == 1620)
        #expect(await pipeline.loadPreviewImage(for: item, previewSource: .preferRAW)?.width == 1800)
        #expect(await pipeline.loadPreviewImage(for: item, previewSource: .preferRaster)?.width == 2048)
        await pipeline.clearCache()
        try bytes.dropLast(hd.count).write(to: jpeg)
        // A malformed HD pointer must not hide a still-readable VGA preview.
        #expect(await pipeline.intermediatePreview(for: item, previewSource: .automatic)?.width == 640)
        #expect(await pipeline.loadPreviewImage(for: item, previewSource: .automatic)?.width == 1800)
    }

    @Test("Standalone JPEGs on SMB use MPF HD, keep VGA fallback, invalidate v3 thumbnails, and defer cold strip loads")
    @MainActor
    func standaloneJPEGAdaptivePreviewAndFallback() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        func makePrimaryWithEXIFThumbnail(width: Int, height: Int) throws -> Data {
            let bytes = NSMutableData()
            let dest = try #require(CGImageDestinationCreateWithData(
                bytes as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
            ))
            CGImageDestinationAddImage(dest, makeTestCGImage(width: width, height: height),
                                       [kCGImageDestinationEmbedThumbnail: true] as CFDictionary)
            try #require(CGImageDestinationFinalize(dest))
            return bytes as Data
        }

        let mpfURL = root.appendingPathComponent("mpf.jpg")
        let plainURL = root.appendingPathComponent("plain.jpg")
        let primary = try makePrimaryWithEXIFThumbnail(width: 2400, height: 1600)
        try primary.write(to: plainURL)

        let vga = makeJPEGData(width: 640, height: 424)
        let hd = makeJPEGData(width: 1620, height: 1080)
        var index = Data(count: 74)
        index[0] = 0x49
        index[1] = 0x49
        writeUInt16LE(42, to: &index, at: 2)
        writeUInt32LE(8, to: &index, at: 4)
        writeUInt16LE(1, to: &index, at: 8)
        writeUInt16LE(0xb002, to: &index, at: 10)
        writeUInt16LE(7, to: &index, at: 12)
        writeUInt32LE(48, to: &index, at: 14)
        writeUInt32LE(26, to: &index, at: 18)
        let offset = UInt32(index.count + primary.count - 2)
        writeUInt32LE(0x010001, to: &index, at: 42)
        writeUInt32LE(UInt32(vga.count), to: &index, at: 46)
        writeUInt32LE(offset, to: &index, at: 50)
        writeUInt32LE(0x010002, to: &index, at: 58)
        writeUInt32LE(UInt32(hd.count), to: &index, at: 62)
        writeUInt32LE(offset + UInt32(vga.count), to: &index, at: 66)
        var mpfBytes = Data([0xff, 0xd8, 0xff, 0xe2, 0, 80, 0x4d, 0x50, 0x46, 0])
        mpfBytes.append(index)
        mpfBytes.append(primary.dropFirst(2))
        mpfBytes.append(vga)
        mpfBytes.append(hd)
        try mpfBytes.write(to: mpfURL)

        let session = CullingSession(storageRootURL: root.appendingPathComponent(".store"), decodedCache: DecodedImageCache())
        try session.openFolder(at: root)
        let mpfItem = try #require(session.items.first { $0.baseName == "mpf" })
        let plainItem = try #require(session.items.first { $0.baseName == "plain" })
        #expect(session.previewRepresentation(for: mpfItem) == .raster)

        session.setStorageVolumeProfile(.networkShare)
        let pipeline = session.mediaPipeline
        await pipeline.applyStorageVolumeProfile(.networkShare)
        #expect(mpfItem.isStandaloneJPEG)
        #expect(session.previewRepresentation(for: mpfItem) == .cameraPreview)
        #expect(session.previewRepresentation(for: plainItem) == .cameraPreview)
        #expect(session.canDisplayFullRAW(for: mpfItem) == false)

        // Old v3 standalone JPEG preview cache must not satisfy v4.
        let oldPlainKey = "\(plainURL.path)#preview#v3#preferRaster#2048"
        await pipeline.cache.storeData(makeJPEGData(width: 160, height: 120), forKey: oldPlainKey)

        // Cold Filmstrip defers neighboring thumbnail loads until the selected standalone JPEG completes.
        session.selectedItemID = mpfItem.id
        session.setViewMode(.filmstrip)
        #expect(session.deferFilmstripDownloads)
        #expect(await session.loadThumbnailImage(for: mpfItem) == nil)
        #expect(await session.loadThumbnailImage(for: plainItem) == nil)
        #expect(await pipeline.intermediatePreview(for: mpfItem, previewSource: .automatic) == nil)
        let mpfPreview = try #require(await session.loadFilmstripPreview(for: mpfItem))
        #expect(mpfPreview.width == 1620)
        #expect(mpfPreview.height == 1080)
        #expect(!session.deferFilmstripDownloads)

        // Explicit Raster toggle switches to the full 2048 px JPEG under its own cache key.
        let autoKey = pipeline.previewCacheKey(for: mpfItem, previewSource: .automatic)
        let rasterKey = pipeline.previewCacheKey(for: mpfItem, previewSource: .preferRaster)
        #expect(autoKey != rasterKey)
        session.togglePreviewSource()
        #expect(session.previewRepresentation(for: mpfItem) == .raster)
        #expect(session.deferFilmstripDownloads)
        let mpfRaster = try #require(await session.loadFilmstripPreview(for: mpfItem))
        #expect(mpfRaster.width == 2048)
        #expect(!session.deferFilmstripDownloads)
        await pipeline.prefetchPreview(for: plainItem, previewSource: .preferRaster)
        #expect(await pipeline.cachedPreviewImage(for: plainItem, previewSource: .preferRaster) == nil)
        session.togglePreviewSource()
        #expect(await session.cachedPreviewImage(for: mpfItem)?.width == 1620)

        // Grid thumbnail for standalone plain JPEG stays compact, while Filmstrip decodes 2048 px (not 160x120).
        let plainGrid = try #require(await pipeline.loadThumbnailImage(for: plainItem, previewSource: .preferRaster))
        #expect(max(plainGrid.width, plainGrid.height) <= 360)
        let plainPreview = try #require(await pipeline.loadPreviewImage(for: plainItem, previewSource: .automatic))
        #expect(plainPreview.width == 2048)

        // Broken MPF HD pointer keeps VGA intermediate and falls back to the 2048 px main JPEG.
        await pipeline.clearCache()
        try mpfBytes.dropLast(hd.count).write(to: mpfURL)
        #expect(await pipeline.intermediatePreview(for: mpfItem, previewSource: .automatic)?.width == 640)
        #expect(await pipeline.loadPreviewImage(for: mpfItem, previewSource: .automatic)?.width == 2048)
    }

    @Test("Automatic rejects a thumbnail-only RAW and retries when the camera preview becomes available")
    @MainActor
    func rejectTinyFinalPreview() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("capture.raf")
        try makeRAF(embedding: makeJPEGData(width: 160, height: 120, orientation: 1)).write(to: url)
        let items = try MediaDiscovery.discoverItems(inSingleDirectory: root, rootURL: root)
        let item = try #require(items.first)
        let pipeline = MediaPipeline(cacheDirectoryURL: root.appendingPathComponent("cache"))
        await pipeline.applyStorageVolumeProfile(.networkShare)
        #expect(await pipeline.loadPreviewImage(for: item, previewSource: .automatic) == nil)
        #expect(await pipeline.loadPreviewImageData(for: item, previewSource: .automatic) == nil)
        try makeRAF(embedding: makeJPEGData(width: 1620, height: 1080, orientation: 1)).write(to: url)
        #expect(await pipeline.loadPreviewImage(for: item, previewSource: .automatic)?.width == 1620)
    }

    @Test("A temporary RAW failure cannot promote the paired JPEG into the RAW grid cache")
    @MainActor
    func pairedPreviewRecovery() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = root.appendingPathComponent("pair.raf")
        let jpeg = root.appendingPathComponent("pair.jpg")
        try makeJPEGData(width: 800, height: 400).write(to: jpeg)
        try makeRAF(embedding: makeJPEGData(width: 400, height: 800)).write(to: raw)
        let items = try MediaDiscovery.discoverItems(inSingleDirectory: root, rootURL: root)
        let item = try #require(items.first)
        let pipeline = MediaPipeline(cacheDirectoryURL: root.appendingPathComponent("cache"))
        await pipeline.applyStorageVolumeProfile(.networkShare)
        let missing = root.appendingPathComponent("offline")
        try FileManager.default.moveItem(at: raw, to: missing)
        let fallback = try #require(await pipeline.loadPreviewImageData(for: item, previewSource: .preferRAW))
        let rasterKey = pipeline.previewCacheKey(for: item, previewSource: .preferRaster)
        #expect(await pipeline.cache.readData(forKey: rasterKey) == fallback)
        #expect(await pipeline.cachedPreviewImage(for: item, previewSource: .preferRAW) == nil)
        let fallbackGrid = try #require(await pipeline.loadThumbnailData(for: item, previewSource: .preferRAW))
        let rasterGridKey = pipeline.thumbnailCacheKey(for: item, previewSource: .preferRaster)
        #expect(await pipeline.cache.readData(forKey: rasterGridKey) == fallbackGrid)
        #expect(await pipeline.cachedThumbnailImage(for: item, previewSource: .preferRAW) == nil)
        try FileManager.default.moveItem(at: missing, to: raw)
        let grid = try #require(await pipeline.loadThumbnailImage(for: item, previewSource: .preferRAW))
        #expect(grid.height > grid.width)
        let preview = try #require(await pipeline.loadPreviewImage(for: item, previewSource: .preferRAW))
        #expect(preview.height > preview.width)
        let raster = try #require(await pipeline.cachedPreviewImage(for: item, previewSource: .preferRaster))
        #expect(raster.width > raster.height)
    }

    @Test("RAWPreviewExtractor extracts Fujifilm .RAF orientation from embedded JPEG EXIF")
    func rawPreviewExtractorRAFOrientationFromEmbeddedJPEG() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let rafURL = root.appendingPathComponent("portrait.raf")
        try makeRAF(embedding: makeJPEGData(width: 400, height: 200, orientation: 6)).write(to: rafURL)

        let result = try #require(await RAWPreviewExtractor.extractEmbeddedPreview(from: rafURL, maxPixelSize: 1024))
        #expect(result.cgImage.height > result.cgImage.width)
    }

    // MARK: - P1-4: DecodedImageCache Tier Retention

    @Test("DecodedImageCache retains all 5x 2048px previews across 200x 360px thumbnail insertions")
    func decodedImageCacheTierRetention() {
        let cache = DecodedImageCache()

        // Insert 5 high-resolution 2048px previews
        for i in 0..<5 {
            let preview = makeTestCGImage(width: 2048, height: 1365)
            cache.setImage(preview, forKey: "item_\(i)#preview#preferRaster#2048")
        }

        // Insert 200 grid 360px thumbnails
        for i in 0..<200 {
            let thumb = makeTestCGImage(width: 360, height: 240)
            cache.setImage(thumb, forKey: "thumb_\(i)#preferRaster#360")
        }

        var survivingPreviews = 0
        for i in 0..<5 {
            if cache.image(forKey: "item_\(i)#preview#preferRaster#2048") != nil {
                survivingPreviews += 1
            }
        }
        #expect(survivingPreviews == 5, "All 5x 2048px previews must survive 200x 360px thumbnail insertions")
    }

    private final class BlockingGate: @unchecked Sendable {
        private let condition = NSCondition()
        private var isOpen = false

        func wait(timeoutSeconds: TimeInterval) {
            condition.lock()
            defer { condition.unlock() }
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while !isOpen {
                if !condition.wait(until: deadline) {
                    break
                }
            }
        }

        func open() {
            condition.lock()
            isOpen = true
            condition.broadcast()
            condition.unlock()
        }
    }

    // MARK: - P0-4: Cooperative Thread Pool Non-Starvation Under 16x Blocking I/O

    @Test("16 concurrent blocking I/O operations on BlockingIOExecutor do not starve cooperative actors (< 20ms)")
    func blockingIOExecutorDoesNotStarveCooperativeActors() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let cache = MediaCache(cacheDirectoryURL: root.appendingPathComponent("cache", isDirectory: true))
        let prefetch = PrefetchCoordinator(
            isItemCached: { _, _ in false },
            previewFetcher: { _, _ in }
        )

        let gate = BlockingGate()
        defer { gate.open() }

        // Launch 16 concurrent blocking operations onto BlockingIOExecutor (up to 500ms timeout,
        // released immediately after measuring cooperative actor latency so parallel tests aren't starved)
        let blockingStorm = Task.detached {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<16 {
                    group.addTask {
                        await BlockingIOExecutor.run(qos: .userInitiated) {
                            gate.wait(timeoutSeconds: 0.5)
                        }
                    }
                }
                for await _ in group {}
            }
        }

        // Give the blocking storm a brief moment to saturate all bounded worker slots
        try? await Task.sleep(nanoseconds: 40_000_000)

        let clock = ContinuousClock()
        let actorLatency = await clock.measure {
            _ = await cache.metrics()
            _ = await prefetch.activeTaskCount
        }

        gate.open()
        #expect(actorLatency < .milliseconds(20), "Cooperative actors must remain responsive (< 20ms) under 16x blocking I/O, got \(actorLatency)")
        await blockingStorm.value
    }

    // MARK: - P1-6: FileProvider OS-Contract Detection, Atomic Cache Insert & Coalesced Cancel

    @Test("StorageVolumeDetector classifies OS-contract FileProvider, ubiquitous, lifs, cifs, webdavfs, and FUSE mounts as .networkShare")
    func storageVolumeDetectorClassifiesFileProviderAndRemoteTypes() {
        let cases: [StorageVolumeDetector.VolumeAttributes] = [
            .init(path: "/Users/alice/Photos", volumeIsLocal: true, volumeIsInternal: true, isUbiquitousItem: true),
            .init(path: "/Users/alice/Photos", volumeIsLocal: true, volumeIsInternal: true, isFileProviderItem: true),
            .init(path: "/Volumes/Share", volumeIsLocal: true, volumeTypeName: "lifs"),
            .init(path: "/Volumes/Share", volumeIsLocal: true, volumeTypeName: "cifs"),
            .init(path: "/Volumes/Share", volumeIsLocal: true, volumeTypeName: "webdavfs"),
            .init(path: "/Volumes/RemoteSSH", volumeIsLocal: true, volumeTypeName: "macfuse"),
            .init(path: "/Volumes/RemoteSSH", volumeIsLocal: true, volumeTypeName: "fuse-t"),
            .init(path: "/Volumes/RemoteSSH", volumeIsLocal: true, volumeTypeName: "sshfs")
        ]

        for attrs in cases {
            #expect(StorageVolumeDetector.profile(for: attrs) == .networkShare, "Expected .networkShare for \(attrs.path) / \(attrs.volumeTypeName ?? "nil")")
        }
    }

    @Test("DirectoryListingCache.insertURL atomically updates listings and lowercased index under concurrent writes")
    func directoryListingCacheAtomicInsertURL() async {
        let dir = URL(fileURLWithPath: "/tmp/pickture_atomic_insert_\(UUID().uuidString)")
        let cache = DirectoryListingCache()
        let initialURL = dir.appendingPathComponent("DSC_0000.ARW")
        cache.setContents([initialURL], for: dir)

        await withTaskGroup(of: Void.self) { group in
            for i in 1...50 {
                let xmpURL = dir.appendingPathComponent(String(format: "DSC_%04d.xmp", i))
                group.addTask {
                    cache.insertURL(xmpURL, for: dir)
                }
            }
            for await _ in group {}
        }

        let all = cache.contents(for: dir) ?? []
        let snapshot = cache.lowercasedIndexSnapshot(for: dir) ?? [:]
        #expect(all.count == 51)
        #expect(snapshot.count == 51)
        for i in 1...50 {
            let key = String(format: "dsc_%04d.xmp", i)
            #expect(cache.fileURL(namedLowercased: key, in: dir) != nil)
            #expect(snapshot[key] != nil)
        }
    }

    @Test("ExifHeaderExtractor avoids opening paired RAW on .networkShare when raster EXIF is present")
    func exifHeaderExtractorSkipsRawOnNetworkShareWhenRasterHasExif() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let jpgURL = root.appendingPathComponent("PAIR_001.JPG")
        let rawURL = root.appendingPathComponent("PAIR_001.ARW")
        try makeJPEGData(width: 100, height: 100, cameraModel: "ILCE-7M4").write(to: jpgURL)
        // Put a distinct lensModel inside the RAW URL so we can tell if RAW was opened
        try makeJPEGData(width: 100, height: 100, cameraModel: "ILCE-7M4", lensModel: "FE 35mm F1.4 GM").write(to: rawURL)

        let jpgFile = MediaFile(url: jpgURL, formatKind: .raster)
        let rawFile = MediaFile(url: rawURL, formatKind: .raw)
        let pair = MediaPair(rawFile: rawFile, rasterFile: jpgFile)
        let item = MediaItem(
            id: "pair_001",
            baseName: "PAIR_001",
            directoryURL: root,
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: jpgFile,
            mediaPair: pair,
            sidecarURL: nil
        )

        let networkExif = ExifHeaderExtractor.extractHeaderExif(for: item, volumeProfile: .networkShare)
        #expect(networkExif.cameraModel == "ILCE-7M4")
        #expect(networkExif.lensModel == nil, "On .networkShare, should not open paired RAW when raster EXIF is already present")

        let ssdExif = ExifHeaderExtractor.extractHeaderExif(for: item, volumeProfile: .internalSSD)
        #expect(ssdExif.cameraModel == "ILCE-7M4")
        #expect(ssdExif.lensModel == "FE 35mm F1.4 GM")
    }

    @Test("MediaPipeline.loadPreviewImage coalesces concurrent requests for the same item")
    @MainActor
    func mediaPipelineLoadPreviewCoalescesConcurrentRequests() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let imgURL = root.appendingPathComponent("coalesce.jpg")
        try makeJPEGData(width: 800, height: 600).write(to: imgURL)
        let file = MediaFile(url: imgURL, formatKind: .raster)
        let item = MediaItem(
            id: file.id,
            baseName: file.baseName,
            directoryURL: root,
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: file,
            mediaPair: nil,
            sidecarURL: nil
        )

        let limiter = HeavyDecodeLimiter(maxConcurrent: 2)
        let pipeline = MediaPipeline(
            cacheDirectoryURL: root.appendingPathComponent("cache", isDirectory: true),
            heavyDecodeLimiter: limiter
        )
        async let first = pipeline.loadPreviewImage(for: item, previewSource: .preferRaster, maxPixelSize: 2048)
        async let second = pipeline.loadPreviewImage(for: item, previewSource: .preferRaster, maxPixelSize: 2048)
        let (img1, img2) = await (first, second)
        #expect(img1 != nil)
        #expect(img2 != nil)
    }

    @Test("Cancelled coalesced loadPreviewImage waiter returns nil immediately while remaining waiter succeeds")
    @MainActor
    func cancelledCoalescedPreviewWaiterReturnsImmediatelyWithoutStalling() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let imgURL = root.appendingPathComponent("coalesce_cancel.jpg")
        try makeJPEGData(width: 800, height: 600).write(to: imgURL)
        let file = MediaFile(url: imgURL, formatKind: .raster)
        let item = MediaItem(
            id: file.id,
            baseName: file.baseName,
            directoryURL: root,
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: file,
            mediaPair: nil,
            sidecarURL: nil
        )

        let limiter = HeavyDecodeLimiter(maxConcurrent: 1)
        let pipeline = MediaPipeline(
            cacheDirectoryURL: root.appendingPathComponent("cache", isDirectory: true),
            heavyDecodeLimiter: limiter
        )

        // Hold the sole decode permit so the shared loadPreviewImage task stays parked
        let permitHeld = AsyncSignal()
        let releasePermit = AsyncSignal()
        let blocker = Task {
            try? await limiter.withPermit {
                await permitHeld.signal()
                await releasePermit.wait()
            }
        }
        await permitHeld.wait()

        let waiterA = Task { @MainActor in
            await pipeline.loadPreviewImage(for: item, previewSource: .preferRaster, maxPixelSize: 2048)
        }
        let waiterB = Task { @MainActor in
            await pipeline.loadPreviewImage(for: item, previewSource: .preferRaster, maxPixelSize: 2048)
        }

        // Allow both waiters to register onto the shared in-flight entry
        try? await Task.sleep(nanoseconds: 25_000_000)

        let cancelClock = ContinuousClock()
        var waiterAResult: CGImage? = nil
        let cancelElapsed = await cancelClock.measure {
            waiterA.cancel()
            waiterAResult = await waiterA.value
        }

        #expect(waiterAResult == nil)
        #expect(cancelElapsed < .milliseconds(100), "Cancelled waiter must return promptly without blocking behind remaining waiter, took \(cancelElapsed)")

        // Release permit; waiterB must still complete and receive the decoded image
        await releasePermit.signal()
        await blocker.value
        let waiterBResult = await waiterB.value
        #expect(waiterBResult != nil)
    }
}
