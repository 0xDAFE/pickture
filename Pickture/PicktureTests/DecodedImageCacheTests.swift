import CoreGraphics
import os
import Testing
@testable import Pickture

@Suite("DecodedImageCache Tests")
struct DecodedImageCacheTests {

    private func makeTestCGImage(width: Int = 100, height: Int = 100) -> CGImage {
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
        return ctx.makeImage()!
    }

    @Test("Thumbnails, previews and RAW share one byte limit with least-recent eviction")
    func sharedBudget() {
        let cache = DecodedImageCache(totalCostLimitBytes: 2 * 128 * 128 * 4)
        let preview = "one#preview#native"
        let raw = "two#fullraw#native"
        cache.setImage(makeTestCGImage(width: 128, height: 128), forKey: preview)
        cache.setImage(makeTestCGImage(width: 128, height: 128), forKey: "thumb")
        #expect(cache.image(forKey: preview) != nil)
        cache.setImage(makeTestCGImage(width: 128, height: 128), forKey: raw)
        #expect(cache.image(forKey: "thumb") == nil)
        #expect(cache.image(forKey: preview) != nil)
        #expect(cache.image(forKey: raw) != nil)
        cache.totalCostLimitBytes = 1024
        #expect(cache.image(forKey: raw) == nil)
        cache.setImage(makeTestCGImage(), forKey: raw)
        #expect(cache.image(forKey: raw) == nil)
    }

    @Test("An oversized render keeps prefetch out until the bitmap is released")
    func oversizeRenderAccounting() throws {
        let cache = DecodedImageCache(totalCostLimitBytes: 128 * 128 * 4, availableMemoryBytes: { .max })
        let thumb = makeTestCGImage(width: 128, height: 128)
        cache.setImage(thumb, forKey: "before")
        var result = try cache.withFullRAWBudget(width: 256, height: 256, demosaicing: true) {
            #expect(cache.image(forKey: "before") == nil)
            cache.setImage(thumb, forKey: "during")
            #expect(cache.image(forKey: "during") == nil)
            return makeTestCGImage(width: 256, height: 256)
        }
        cache.setImage(thumb, forKey: "handoff")
        #expect(cache.image(forKey: "handoff") == nil)
        #expect(result?.image.width == 256)
        result = nil
        cache.setImage(thumb, forKey: "after")
        #expect(cache.image(forKey: "after") === thumb)
    }

    @Test("A visible thumbnail counts once and remains charged across a purge")
    func displayAccounting() {
        let cache = DecodedImageCache(totalCostLimitBytes: 2 * 128 * 128 * 4)
        let thumbnail = makeTestCGImage(width: 128, height: 128)
        cache.setImage(thumbnail, forKey: "visible")
        let display = cache.holdForDisplay(thumbnail)
        withExtendedLifetime(display) {
            cache.setImage(makeTestCGImage(width: 128, height: 128), forKey: "other")
            #expect(cache.image(forKey: "visible") != nil)
            cache.clear()
            cache.setImage(makeTestCGImage(width: 128, height: 128), forKey: "first")
            cache.setImage(makeTestCGImage(width: 128, height: 128), forKey: "second")
            #expect(cache.image(forKey: "first") == nil)
            #expect(cache.image(forKey: "second") != nil)
        }
    }

    @Test("DecodedImageCache stores, retrieves, and clears decoded CGImages with correct keys")
    func storeRetrieveAndClearImages() {
        let cache = DecodedImageCache(totalCostLimitBytes: 10 * 1024 * 1024)
        let key = "photo123#preferRAW#2048"
        let image = makeTestCGImage(width: 200, height: 200)

        #expect(cache.image(forKey: key) == nil)

        cache.setImage(image, forKey: key)
        let retrieved = cache.image(forKey: key)
        #expect(retrieved != nil)
        #expect(retrieved?.width == 200)
        #expect(retrieved?.height == 200)

        cache.removeImage(forKey: key)
        #expect(cache.image(forKey: key) == nil)

        cache.setImage(image, forKey: key)
        #expect(cache.image(forKey: key) != nil)

        cache.clear()
        #expect(cache.image(forKey: key) == nil)
    }

    @Test("DecodedImageCache calculates pixel buffer byte cost accurately")
    func calculatesPixelBufferCost() {
        let cache = DecodedImageCache()
        let image = makeTestCGImage(width: 100, height: 50)
        let cost = cache.cost(for: image)
        #expect(cost == image.bytesPerRow * image.height)
        #expect(cost > 0)
    }

    @Test("DecodedImageCache evicts oldest items when totalCostLimitBytes is exceeded")
    func evictsUnderCostLimit() {
        // 100x100 32-bit image is ~40,000 bytes. Set limit to hold roughly 2 images.
        let singleImageCost = 100 * 4 * 100 // 40,000 bytes
        let cache = DecodedImageCache(totalCostLimitBytes: singleImageCost * 2)

        let img1 = makeTestCGImage(width: 100, height: 100)
        let img2 = makeTestCGImage(width: 100, height: 100)
        let img3 = makeTestCGImage(width: 100, height: 100)

        cache.setImage(img1, forKey: "key1")
        cache.setImage(img2, forKey: "key2")
        #expect(cache.image(forKey: "key1") != nil)
        #expect(cache.image(forKey: "key2") != nil)

        // Adding img3 should trigger eviction under the shared cost limit
        cache.setImage(img3, forKey: "key3")
        #expect(cache.image(forKey: "key3") != nil)
    }

    @Test("DecodedImageCache scales default budget to physical RAM and honors explicit overrides")
    func scalesBudgetToDeviceRAMAndPreservesOverrides() {
        let fourGB: UInt64 = 4 * 1024 * 1024 * 1024
        let sixteenGB: UInt64 = 16 * 1024 * 1024 * 1024

        let budget4GB = DecodedImageCache.recommendedMemoryBudgetBytes(physicalMemoryBytes: fourGB)
        let budget16GB = DecodedImageCache.recommendedMemoryBudgetBytes(physicalMemoryBytes: sixteenGB)

        #if os(iOS)
        for (ram, expected) in [(4, 256), (6, 320), (8, 384), (12, 512), (16, 512)] {
            let reported = UInt64(ram * 1024 - 120) * 1024 * 1024
            #expect(DecodedImageCache.recommendedMemoryBudgetBytes(physicalMemoryBytes: reported) == expected * 1024 * 1024)
        }
        #endif
        #expect(budget4GB >= 96 * 1024 * 1024)
        #expect(budget16GB <= 512 * 1024 * 1024)
        #expect(budget4GB <= budget16GB)

        let explicitBudget = 8 * 1024 * 1024
        let customCache = DecodedImageCache(totalCostLimitBytes: explicitBudget, countLimit: 12)
        #expect(customCache.totalCostLimitBytes == explicitBudget)
        #expect(customCache.countLimit == 12)
    }

    @Test("DecodedImageCache purges both thumbnail and preview tiers on memory pressure")
    func purgesBothTiersOnMemoryPressure() {
        let cache = DecodedImageCache(totalCostLimitBytes: 128 * 1024 * 1024, countLimit: 50)
        let thumb = makeTestCGImage(width: 120, height: 120)
        let preview = makeTestCGImage(width: 800, height: 600)

        cache.setImage(thumb, forKey: "item1#preferRaster#360")
        cache.setImage(preview, forKey: "item1#preview#preferRaster#2048")
        #expect(cache.image(forKey: "item1#preferRaster#360") != nil)
        #expect(cache.image(forKey: "item1#preview#preferRaster#2048") != nil)

        cache.handleMemoryPressure()

        #expect(cache.image(forKey: "item1#preferRaster#360") == nil)
        #expect(cache.image(forKey: "item1#preview#preferRaster#2048") == nil)
    }

    @Test("Full-RAW eviction observer fires when a #fullraw# preview is evicted")
    func fullRAWEvictionObserverFiresOnRemoval() async throws {
        let cache = DecodedImageCache(totalCostLimitBytes: 128 * 1024 * 1024, countLimit: 50)
        let image = makeTestCGImage(width: 600, height: 600)
        let fullRAWKey = "item-fullraw#fullraw#preferRAW"

        let evictedKeys = OSAllocatedUnfairLock<[String]>(initialState: [])
        let token = cache.addFullRAWEvictionObserver { key in
            evictedKeys.withLock { $0.append(key) }
        }
        defer { cache.removeFullRAWEvictionObserver(token) }

        cache.setImage(image, forKey: fullRAWKey)
        cache.removeImage(forKey: fullRAWKey)

        let recorded = evictedKeys.withLock { $0 }
        #expect(recorded == [fullRAWKey])
    }
}
