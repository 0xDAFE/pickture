import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Pickture

@Suite("MediaPipeline Tests", .serialized)
@MainActor
struct MediaPipelineTests {

    private func makeTemporaryDirectory() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaPipelineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func writeSampleRasterImage(to url: URL, red: UInt8 = 100, green: UInt8 = 150, blue: UInt8 = 200, width: Int = 96, height: Int = 96) throws {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for idx in stride(from: 0, to: pixels.count, by: 4) {
            pixels[idx] = red
            pixels[idx + 1] = green
            pixels[idx + 2] = blue
            pixels[idx + 3] = 255
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try (mutableData as Data).write(to: url)
    }

    private func makeStandaloneMediaItem(fileURL: URL) -> MediaItem {
        let file = MediaFile(url: fileURL, formatKind: .raster)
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

    @Test("Disk hits honor the requested pixel bounds even when the cached JPEG is a larger RAW preview")
    func boundedDiskDecoding() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("embedded.jpg")
        try writeSampleRasterImage(to: url, width: 1920, height: 1080)
        let item = makeStandaloneMediaItem(fileURL: url)
        let bytes = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        let pipeline = MediaPipeline(cacheDirectoryURL: root.appendingPathComponent("cache"))
        let thumb = pipeline.thumbnailCacheKey(for: item, previewSource: .preferRaster)
        let preview = pipeline.previewCacheKey(for: item, previewSource: .preferRaster, maxPixelSize: 1024)
        for key in [thumb, preview] {
            await pipeline.cache.storeData(bytes, forKey: key)
        }
        let grid = await pipeline.loadThumbnailImage(for: item, previewSource: .preferRaster)
        let large = await pipeline.loadPreviewImage(for: item, previewSource: .preferRaster, maxPixelSize: 1024)
        #expect(grid?.width == 360)
        #expect(large?.width == 1024)
        DecodedImageCache.shared.removeImage(forKey: thumb)
        DecodedImageCache.shared.removeImage(forKey: preview)
        let cachedGrid = await pipeline.cachedThumbnailImage(for: item, previewSource: .preferRaster)
        let cachedLarge = await pipeline.cachedPreviewImage(for: item, previewSource: .preferRaster, maxPixelSize: 1024)
        #expect(cachedGrid?.width == 360)
        #expect(cachedLarge?.width == 1024)
        #expect(await pipeline.cache.readData(forKey: thumb) == bytes)
    }

    @Test("Network grid reuses the matching filmstrip preview when the original is offline")
    func networkGridReusesPreview() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("preview.jpg")
        try writeSampleRasterImage(to: url, width: 1200, height: 800)
        let item = makeStandaloneMediaItem(fileURL: url)
        let bytes = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        let pipeline = MediaPipeline(cacheDirectoryURL: root.appendingPathComponent("cache"))
        await pipeline.applyStorageVolumeProfile(.networkShare)
        let key = pipeline.previewCacheKey(for: item, previewSource: .preferRaster)
        await pipeline.cache.storeData(bytes, forKey: key)
        let grid = await pipeline.loadThumbnailImage(for: item, previewSource: .preferRaster)
        #expect(grid?.width == 360)
        let data = try #require(await pipeline.loadThumbnailData(for: item, previewSource: .preferRaster, maxPixelSize: 240))
        let thumbnail = await ImageDecoderActor.shared.decode(from: data)
        #expect(thumbnail?.width == 240)
        #expect(await pipeline.isThumbnailCached(for: item, previewSource: .preferRaster, maxPixelSize: 240))
        #expect(await pipeline.cache.readData(forKey: key) == bytes)
    }

    @Test("MediaPipeline initializes with default quota, 0 cached bytes, and custom parameters")
    func pipelineInitializationAndLimits() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pipelineDefault = MediaPipeline(cacheDirectoryURL: tempDir.appendingPathComponent("cache1"))
        #expect(pipelineDefault.totalCachedBytes == 0)
        #expect(pipelineDefault.cacheSizeLimitBytes == MediaCache.defaultQuotaBytes)

        let customLimit: Int64 = 500 * 1024 * 1024
        let pipelineCustom = MediaPipeline(
            cacheDirectoryURL: tempDir.appendingPathComponent("cache2"),
            initialLimitBytes: customLimit,
            maxConcurrentThumbnailWorkers: 2
        )
        #expect(pipelineCustom.totalCachedBytes == 0)
        #expect(pipelineCustom.cacheSizeLimitBytes == customLimit)
    }

    @Test("Thumbnail loading caches data, exposes CGImage, and returns cached data on repeat calls")
    func thumbnailLoadingAndCaching() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imageURL = tempDir.appendingPathComponent("photo1.jpg")
        try writeSampleRasterImage(to: imageURL)
        let item = makeStandaloneMediaItem(fileURL: imageURL)

        let pipeline = MediaPipeline(cacheDirectoryURL: tempDir.appendingPathComponent("cache"))

        // Before loading: item is not cached
        #expect(await !pipeline.isThumbnailCached(for: item, previewSource: .preferRaster))
        #expect(await pipeline.cachedThumbnailImage(for: item, previewSource: .preferRaster) == nil)

        // Load thumbnail data
        let loadedData = try #require(await pipeline.loadThumbnailData(for: item, previewSource: .preferRaster, maxPixelSize: 360))
        #expect(!loadedData.isEmpty)

        // Now cached
        #expect(await pipeline.isThumbnailCached(for: item, previewSource: .preferRaster))
        let cachedImage = try #require(await pipeline.cachedThumbnailImage(for: item, previewSource: .preferRaster))
        #expect(cachedImage.width > 0)
        #expect(cachedImage.height > 0)
        #expect(pipeline.totalCachedBytes > 0)

        // Repeat call hits cache
        let cachedData = try #require(await pipeline.loadThumbnailData(for: item, previewSource: .preferRaster, maxPixelSize: 360))
        #expect(cachedData == loadedData)
    }

    @Test("Preview image loading caches distinct preview data and generates valid CGImage")
    func previewLoadingAndCachingWithDistinctKeys() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imageURL = tempDir.appendingPathComponent("photo2.jpg")
        try writeSampleRasterImage(to: imageURL, width: 200, height: 200)
        let item = makeStandaloneMediaItem(fileURL: imageURL)

        let pipeline = MediaPipeline(cacheDirectoryURL: tempDir.appendingPathComponent("cache"))

        let thumbKey = pipeline.thumbnailCacheKey(for: item, previewSource: .preferRaster, maxPixelSize: 360)
        let previewKey = pipeline.previewCacheKey(for: item, previewSource: .preferRaster, maxPixelSize: 2048)
        #expect(thumbKey != previewKey)
        #expect(previewKey.contains("#preview#"))

        // Preview before load
        #expect(await pipeline.cachedPreviewImage(for: item, previewSource: .preferRaster) == nil)

        // Load preview
        let previewData = try #require(await pipeline.loadPreviewImageData(for: item, previewSource: .preferRaster, maxPixelSize: 2048))
        #expect(!previewData.isEmpty)

        // Preview after load
        let previewCG = try #require(await pipeline.cachedPreviewImage(for: item, previewSource: .preferRaster))
        #expect(previewCG.width > 0)
        #expect(previewCG.height > 0)
    }

    @Test("Thumbnail queue executes requests in LIFO order")
    func thumbnailQueueLIFOPriority() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pipeline = MediaPipeline(
            cacheDirectoryURL: tempDir.appendingPathComponent("cache"),
            maxConcurrentThumbnailWorkers: 1
        )

        let queue = pipeline.thumbnailQueue
        let orderTracker = ExecutionOrderTracker()
        let blockerStarted = AsyncSignal()
        let blockerRelease = AsyncSignal()

        let blockerTask = Task {
            await queue.enqueue(id: "blocker") {
                await blockerStarted.signal()
                await blockerRelease.wait()
                return Data("blocker".utf8)
            }
        }

        await blockerStarted.wait()

        let task1 = Task {
            await queue.enqueue(id: "item1") {
                await orderTracker.record("item1")
                return Data("item1".utf8)
            }
        }
        while await queue.pendingCount < 1 {
            await Task.yield()
        }

        let task2 = Task {
            await queue.enqueue(id: "item2") {
                await orderTracker.record("item2")
                return Data("item2".utf8)
            }
        }
        while await queue.pendingCount < 2 {
            await Task.yield()
        }

        let task3 = Task {
            await queue.enqueue(id: "item3") {
                await orderTracker.record("item3")
                return Data("item3".utf8)
            }
        }
        while await queue.pendingCount < 3 {
            await Task.yield()
        }

        await blockerRelease.signal()
        _ = await blockerTask.value
        _ = await task3.value
        _ = await task2.value
        _ = await task1.value

        let order = await orderTracker.order
        #expect(order == ["item3", "item2", "item1"])
    }

    @Test("Thumbnail cancellation cancels pending worker immediately")
    func thumbnailCancellation() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pipeline = MediaPipeline(
            cacheDirectoryURL: tempDir.appendingPathComponent("cache"),
            maxConcurrentThumbnailWorkers: 1
        )
        let queue = pipeline.thumbnailQueue
        let blockerStarted = AsyncSignal()
        let blockerRelease = AsyncSignal()

        let blockerTask = Task {
            await queue.enqueue(id: "blocker") {
                await blockerStarted.signal()
                await blockerRelease.wait()
                return Data("blocker".utf8)
            }
        }
        await blockerStarted.wait()

        let imageURL = tempDir.appendingPathComponent("photo_cancel.jpg")
        try writeSampleRasterImage(to: imageURL)
        let item = makeStandaloneMediaItem(fileURL: imageURL)

        let loadTask = Task {
            await pipeline.loadThumbnailData(for: item, previewSource: .preferRaster)
        }

        while await queue.pendingCount < 1 {
            await Task.yield()
        }

        // Cancel the pending thumbnail
        await pipeline.cancelThumbnailImmediately(for: item, previewSource: .preferRaster)

        await blockerRelease.signal()
        _ = await blockerTask.value
        let result = await loadTask.value
        #expect(result == nil)
        #expect(await !pipeline.isThumbnailCached(for: item, previewSource: .preferRaster))
    }

    @Test("Cache quota clamping and LRU eviction under byte quota")
    func cacheQuotaClampingAndEviction() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pipeline = MediaPipeline(cacheDirectoryURL: tempDir.appendingPathComponent("cache"))

        // Clamping checks
        pipeline.setUserConfiguredCacheSizeLimitBytes(10 * 1024 * 1024)
        #expect(pipeline.cacheSizeLimitBytes == MediaCache.minUserQuotaBytes)

        pipeline.setUserConfiguredCacheSizeLimitBytes(50 * 1024 * 1024 * 1024)
        #expect(pipeline.cacheSizeLimitBytes == MediaCache.maxUserQuotaBytes)

        // Store two items
        let item1URL = tempDir.appendingPathComponent("item1.jpg")
        let item2URL = tempDir.appendingPathComponent("item2.jpg")
        try writeSampleRasterImage(to: item1URL)
        try writeSampleRasterImage(to: item2URL)
        let item1 = makeStandaloneMediaItem(fileURL: item1URL)
        let item2 = makeStandaloneMediaItem(fileURL: item2URL)

        _ = try #require(await pipeline.loadThumbnailData(for: item1, previewSource: .preferRaster))
        _ = try #require(await pipeline.loadThumbnailData(for: item2, previewSource: .preferRaster))

        #expect(await pipeline.isThumbnailCached(for: item1, previewSource: .preferRaster))
        #expect(await pipeline.isThumbnailCached(for: item2, previewSource: .preferRaster))

        let total = pipeline.totalCachedBytes
        #expect(total > 0)

        // Evict item1 by setting quota lower than total bytes but >= item2's size
        await pipeline.setCacheSizeLimitBytes(total / 2)
        #expect(pipeline.totalCachedBytes <= total / 2)
        #expect(await !pipeline.isThumbnailCached(for: item1, previewSource: .preferRaster))
        #expect(await pipeline.isThumbnailCached(for: item2, previewSource: .preferRaster))
    }

    @Test("clearCache removes all entries and flushIndexImmediately writes index to disk")
    func clearCacheAndFlushIndex() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheDir = tempDir.appendingPathComponent("cache")
        let pipeline = MediaPipeline(cacheDirectoryURL: cacheDir)

        let itemURL = tempDir.appendingPathComponent("item.jpg")
        try writeSampleRasterImage(to: itemURL)
        let item = makeStandaloneMediaItem(fileURL: itemURL)

        _ = try #require(await pipeline.loadThumbnailData(for: item, previewSource: .preferRaster))
        #expect(pipeline.totalCachedBytes > 0)
        #expect(await pipeline.isThumbnailCached(for: item, previewSource: .preferRaster))

        await pipeline.clearCache()
        #expect(pipeline.totalCachedBytes == 0)
        #expect(await !pipeline.isThumbnailCached(for: item, previewSource: .preferRaster))

        await pipeline.flushIndexImmediately()
        let indexFile = pipeline.cache.indexFileURL
        #expect(FileManager.default.fileExists(atPath: indexFile.path))
    }

    @Test("Preview image loading bounds decode concurrency with HeavyDecodeLimiter")
    func previewLoadingThrottledViaHeavyDecodeLimiter() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pipeline = MediaPipeline(cacheDirectoryURL: tempDir.appendingPathComponent("cache"))

        var items: [MediaItem] = []
        for i in 1...4 {
            let imageURL = tempDir.appendingPathComponent("preview_\(i).jpg")
            try writeSampleRasterImage(to: imageURL, width: 120, height: 120)
            items.append(makeStandaloneMediaItem(fileURL: imageURL))
        }

        await withTaskGroup(of: Data?.self) { group in
            for item in items {
                group.addTask {
                    await pipeline.loadPreviewImageData(for: item, previewSource: .preferRaster)
                }
            }
            for await res in group {
                #expect(res != nil)
            }
        }

        #expect(pipeline.totalCachedBytes > 0)
    }

    @Test("cancelThumbnail method cancels queued requests without detached task")
    func cancelThumbnailAsyncMethod() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pipeline = MediaPipeline(
            cacheDirectoryURL: tempDir.appendingPathComponent("cache"),
            maxConcurrentThumbnailWorkers: 1
        )
        let queue = pipeline.thumbnailQueue
        let blockerStarted = AsyncSignal()
        let blockerRelease = AsyncSignal()

        let blockerTask = Task {
            await queue.enqueue(id: "blocker") {
                await blockerStarted.signal()
                await blockerRelease.wait()
                return Data("blocker".utf8)
            }
        }
        await blockerStarted.wait()

        let imageURL = tempDir.appendingPathComponent("cancel_photo.jpg")
        try writeSampleRasterImage(to: imageURL)
        let item = makeStandaloneMediaItem(fileURL: imageURL)

        let loadTask = Task {
            await pipeline.loadThumbnailData(for: item, previewSource: .preferRaster)
        }

        while await queue.pendingCount < 1 {
            await Task.yield()
        }

        pipeline.cancelThumbnail(for: item, previewSource: .preferRaster)

        while await queue.pendingCount > 0 {
            await Task.yield()
        }

        await blockerRelease.signal()
        _ = await blockerTask.value
        let result = await loadTask.value
        #expect(result == nil)
    }

    @Test("Direct display pipeline loads CGImage, caches in DecodedImageCache, and hits RAM on repeat")
    func directDisplayAndInMemoryCaching() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        DecodedImageCache.shared.clear()

        let pipeline = MediaPipeline(cacheDirectoryURL: tempDir.appendingPathComponent("cache"))
        let imageURL = tempDir.appendingPathComponent("direct_photo.jpg")
        try writeSampleRasterImage(to: imageURL, width: 300, height: 200)
        let item = makeStandaloneMediaItem(fileURL: imageURL)

        // Initial load: returns CGImage directly
        let image = try #require(await pipeline.loadThumbnailImage(for: item, previewSource: .preferRaster, maxPixelSize: 360))
        #expect(image.width > 0)

        // Verify it is immediately present in DecodedImageCache
        let key = pipeline.thumbnailCacheKey(for: item, previewSource: .preferRaster, maxPixelSize: 360)
        let memoryHit = DecodedImageCache.shared.image(forKey: key)
        #expect(memoryHit != nil)
        #expect(memoryHit?.width == image.width)

        // Repeated cachedThumbnailImage returns from memory
        let cached = await pipeline.cachedThumbnailImage(for: item, previewSource: .preferRaster, maxPixelSize: 360)
        #expect(cached != nil)

        // Preview direct display
        let previewImage = try #require(await pipeline.loadPreviewImage(for: item, previewSource: .preferRaster, maxPixelSize: 2048))
        #expect(previewImage.width > 0)
        let previewKey = pipeline.previewCacheKey(for: item, previewSource: .preferRaster, maxPixelSize: 2048)
        #expect(DecodedImageCache.shared.image(forKey: previewKey) != nil)
    }

    @Test("A raster thumbnail inside an unrecognized RAW cannot become Full RAW")
    func refuseUnsupportedRAW() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("photo.ARW")
        try writeSampleRasterImage(to: url)
        let file = MediaFile(url: url, formatKind: .raw)
        let item = MediaItem(id: file.id, baseName: file.baseName, directoryURL: root,
                             relativeDirectoryPath: "", kind: .photo, primaryFile: file,
                             mediaPair: nil, sidecarURL: nil)
        let pipeline = MediaPipeline(cacheDirectoryURL: root.appendingPathComponent("cache"))
        #expect(await pipeline.loadFullRAW(for: item) == nil)
    }

    @Test("Low process headroom blocks cold and disk Full RAW loads while previews still work")
    func lowMemoryFullRAW() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("photo.jpg")
        try writeSampleRasterImage(to: url, width: 400, height: 300)
        let item = makeStandaloneMediaItem(fileURL: url)
        let cache = DecodedImageCache(availableMemoryBytes: { 1024 })
        let pipeline = MediaPipeline(cacheDirectoryURL: root.appendingPathComponent("cache"), decodedCache: cache)
        #expect(await pipeline.loadFullRAW(for: item) == nil)
        #expect(await pipeline.loadPreviewImage(for: item, previewSource: .preferRaster) != nil)
        let key = pipeline.fullRAWCacheKey(for: item)
        await pipeline.cache.storeData(try Data(contentsOf: url), forKey: key)
        try FileManager.default.removeItem(at: url)
        #expect(await pipeline.cachedFullRAWImage(for: item) == nil)
        #expect(await pipeline.loadFullRAW(for: item) == nil)
        #expect(await pipeline.cache.contains(key: key))
    }

    @Test("On-demand full RAW demosaic loads image and persists HEIC cache entry")
    func onDemandFullRAWPersistence() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        DecodedImageCache.shared.clear()

        let pipeline = MediaPipeline(cacheDirectoryURL: tempDir.appendingPathComponent("cache"))
        let imageURL = tempDir.appendingPathComponent("raw_photo.jpg")
        try writeSampleRasterImage(to: imageURL, width: 400, height: 300)
        let item = makeStandaloneMediaItem(fileURL: imageURL)

        let fullImage = try #require(await pipeline.loadFullRAW(for: item))
        #expect(fullImage.width > 0)
        let fullRawKey = pipeline.fullRAWCacheKey(for: item)
        #expect(DecodedImageCache.shared.image(forKey: fullRawKey) != nil)
        #expect(await pipeline.cachedFullRAWImage(for: item) != nil)
    }

    @Test("loadFullRAW deduplicates concurrent requests and cancelAll cancels in-flight loads cleanly")
    func fullRAWDeduplicationAndCancelAll() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        DecodedImageCache.shared.clear()

        let pipeline = MediaPipeline(cacheDirectoryURL: tempDir.appendingPathComponent("cache"))
        let imageURL = tempDir.appendingPathComponent("dedup_raw.jpg")
        try writeSampleRasterImage(to: imageURL, width: 320, height: 240)
        let item = makeStandaloneMediaItem(fileURL: imageURL)

        async let first = pipeline.loadFullRAW(for: item)
        async let second = pipeline.loadFullRAW(for: item)
        let results = await [first, second]
        #expect(results[0] != nil)
        #expect(results[1] != nil)

        DecodedImageCache.shared.clear()
        let previewTask = Task {
            await pipeline.loadPreviewImage(for: item, previewSource: .preferRaster, maxPixelSize: 2048)
        }
        let fullTask = Task {
            await pipeline.loadFullRAW(for: item)
        }
        pipeline.cancelAll()
        _ = await previewTask.value
        _ = await fullTask.value
    }

    @Test("clearCache cancels pending persistence writes and prevents stale cache entries")
    func clearCacheCancelsPendingPersistence() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        DecodedImageCache.shared.clear()
        let pipeline = MediaPipeline(cacheDirectoryURL: tempDir.appendingPathComponent("cache"))

        var items: [MediaItem] = []
        for i in 1...6 {
            let imageURL = tempDir.appendingPathComponent("clear_race_\(i).jpg")
            try writeSampleRasterImage(to: imageURL, width: 120, height: 120)
            items.append(makeStandaloneMediaItem(fileURL: imageURL))
        }

        for item in items {
            _ = await pipeline.loadThumbnailImage(for: item, previewSource: .preferRaster, maxPixelSize: 360)
        }
        await pipeline.clearCache()

        #expect(pipeline.totalCachedBytes == 0)
        for item in items {
            #expect(await !pipeline.isThumbnailCached(for: item, previewSource: .preferRaster, maxPixelSize: 360))
        }
    }

    @Test("RAWPreviewExtractor rejects corrupt RAF and CR3 embedded preview lengths exceeding file size")
    func rawPreviewExtractorRejectsOversizedLengths() async throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Corrupt RAF: magic "FUJIFILMCCD-RAW", valid offset 160, bogus 2 GB length
        let rafURL = tempDir.appendingPathComponent("corrupt.raf")
        var rafData = Data(count: 256)
        rafData.replaceSubrange(0..<15, with: Data("FUJIFILMCCD-RAW".utf8))
        let offsetBE = UInt32(160).bigEndian
        let bogusLengthBE = UInt32(2_000_000_000).bigEndian
        withUnsafeBytes(of: offsetBE) { rafData.replaceSubrange(84..<88, with: $0) }
        withUnsafeBytes(of: bogusLengthBE) { rafData.replaceSubrange(88..<92, with: $0) }
        try rafData.write(to: rafURL)
        #expect(await RAWPreviewExtractor.extractEmbeddedPreview(from: rafURL, maxPixelSize: 1024) == nil)

        // Corrupt CR3: ftyp header + "PRVW" fourcc with bogus 1 GB boxSize
        let cr3URL = tempDir.appendingPathComponent("corrupt.cr3")
        var cr3Data = Data(count: 256)
        cr3Data.replaceSubrange(4..<8, with: Data("ftyp".utf8))
        let boxSizeBE = UInt32(1_000_000_000).bigEndian
        withUnsafeBytes(of: boxSizeBE) { cr3Data.replaceSubrange(64..<68, with: $0) }
        cr3Data.replaceSubrange(68..<72, with: Data("PRVW".utf8))
        try cr3Data.write(to: cr3URL)
        #expect(await RAWPreviewExtractor.extractEmbeddedPreview(from: cr3URL, maxPixelSize: 1024) == nil)
    }
}

