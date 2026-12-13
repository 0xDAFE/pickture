import CoreGraphics
import Foundation

nonisolated private final class CGImageBox: NSObject {
    let image: CGImage

    init(image: CGImage) {
        self.image = image
    }
}

/// A thread-safe, tier-separated bounded in-memory cache of decoded uncompressed pixel buffers (`CGImage`).
///
/// Thumbnails (<= 512px) and high-resolution previews / full RAWs are stored in isolated `NSCache` tiers
/// so scrolling through hundreds of 360px grid or filmstrip thumbnails cannot evict 2048px Filmstrip
/// previews or the ADR-0007 immediate predecessor (`i - 1`).
///
/// - Note: Concurrency Safety Invariant: Marked `@unchecked Sendable` because the underlying storage
///   uses `NSCache<NSString, CGImageBox>` instances (internally synchronized) and an `NSLock` for
///   limit configuration updates.
public nonisolated final class DecodedImageCache: @unchecked Sendable {
    public static let shared = DecodedImageCache()

    private static let highResDimensionThreshold = 512
    private static let tierSplitBudgetThresholdBytes = 64 * 1024 * 1024

    private let thumbnailCache = NSCache<NSString, CGImageBox>()
    private let previewCache = NSCache<NSString, CGImageBox>()
    private let configLock = NSLock()
    private var _totalCostLimitBytes: Int
    private var _countLimit: Int

    public var totalCostLimitBytes: Int {
        get { configLock.withLock { _totalCostLimitBytes } }
        set {
            configLock.withLock {
                _totalCostLimitBytes = newValue
                applyLimitsLocked()
            }
        }
    }

    public var countLimit: Int {
        get { configLock.withLock { _countLimit } }
        set {
            configLock.withLock {
                _countLimit = newValue
                applyLimitsLocked()
            }
        }
    }

    public init(totalCostLimitBytes: Int = 512 * 1024 * 1024, countLimit: Int = 50) {
        self._totalCostLimitBytes = totalCostLimitBytes
        self._countLimit = countLimit
        thumbnailCache.name = "com.pickture.DecodedImageCache.thumbnails"
        previewCache.name = "com.pickture.DecodedImageCache.previews"
        applyLimitsLocked()
    }

    private func applyLimitsLocked() {
        if _totalCostLimitBytes >= Self.tierSplitBudgetThresholdBytes {
            // Allocate 25% of RAM budget to high-count thumbnail tier and 75% to previews / full RAWs
            thumbnailCache.totalCostLimit = _totalCostLimitBytes / 4
            previewCache.totalCostLimit = _totalCostLimitBytes - thumbnailCache.totalCostLimit
            thumbnailCache.countLimit = max(_countLimit * 10, 500)
            previewCache.countLimit = _countLimit
        } else {
            // Small explicit test budgets apply directly to each tier
            thumbnailCache.totalCostLimit = _totalCostLimitBytes
            previewCache.totalCostLimit = _totalCostLimitBytes
            thumbnailCache.countLimit = _countLimit
            previewCache.countLimit = _countLimit
        }
    }

    private static func isHighResolutionKey(_ key: String) -> Bool {
        key.contains("#preview#") || key.contains("#fullraw#")
    }

    public func image(forKey key: String) -> CGImage? {
        let nsKey = key as NSString
        if Self.isHighResolutionKey(key) {
            return previewCache.object(forKey: nsKey)?.image ?? thumbnailCache.object(forKey: nsKey)?.image
        } else {
            return thumbnailCache.object(forKey: nsKey)?.image ?? previewCache.object(forKey: nsKey)?.image
        }
    }

    public func setImage(_ image: CGImage, forKey key: String) {
        let cost = self.cost(for: image)
        let nsKey = key as NSString
        let box = CGImageBox(image: image)
        let isHighRes = Self.isHighResolutionKey(key) || max(image.width, image.height) > Self.highResDimensionThreshold
        if isHighRes {
            thumbnailCache.removeObject(forKey: nsKey)
            previewCache.setObject(box, forKey: nsKey, cost: cost)
        } else {
            previewCache.removeObject(forKey: nsKey)
            thumbnailCache.setObject(box, forKey: nsKey, cost: cost)
        }
    }

    public func removeImage(forKey key: String) {
        let nsKey = key as NSString
        thumbnailCache.removeObject(forKey: nsKey)
        previewCache.removeObject(forKey: nsKey)
    }

    public func clear() {
        thumbnailCache.removeAllObjects()
        previewCache.removeAllObjects()
    }

    public func cost(for image: CGImage) -> Int {
        image.bytesPerRow * image.height
    }
}
