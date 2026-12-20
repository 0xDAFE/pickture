import CoreGraphics
import Foundation
import os

nonisolated private final class CGImageBox: NSObject {
    let key: String
    let image: CGImage

    init(key: String, image: CGImage) {
        self.key = key
        self.image = image
    }
}

/// Relays `NSCache` evictions for `#fullraw#` preview keys without holding locks across callbacks.
///
/// - Note: Concurrency Safety Invariant: Marked `@unchecked Sendable` because mutable observer
///   storage is protected solely by `observersLock` (`OSAllocatedUnfairLock`) and handlers are copied
///   out before invocation.
nonisolated private final class PreviewCacheEvictionDelegate: NSObject, NSCacheDelegate, @unchecked Sendable {
    private let observersLock = OSAllocatedUnfairLock<[UUID: @Sendable (String) -> Void]>(initialState: [:])

    func addObserver(_ handler: @escaping @Sendable (String) -> Void) -> UUID {
        let id = UUID()
        observersLock.withLock { state in
            state[id] = handler
        }
        return id
    }

    func removeObserver(_ id: UUID) {
        observersLock.withLock { state in
            _ = state.removeValue(forKey: id)
        }
    }

    func cache(_ cache: NSCache<AnyObject, AnyObject>, willEvictObject obj: Any) {
        guard let box = obj as? CGImageBox, box.key.contains("#fullraw#") else { return }
        let handlers = observersLock.withLock { Array($0.values) }
        for handler in handlers {
            handler(box.key)
        }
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

    public static let defaultTotalCostLimitBytes: Int = recommendedMemoryBudgetBytes()

    /// Computes a safe default pixel cache budget scaled to physical device RAM.
    /// On iOS/iPadOS, caps between 96 MB and 192 MB to stay well below jetsam OOM limits
    /// while leaving headroom for SwiftUI/CoreAnimation textures and transient decode buffers.
    public static func recommendedMemoryBudgetBytes(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        #if os(iOS)
        let minBudget: UInt64 = 96 * 1024 * 1024
        let maxBudget: UInt64 = 192 * 1024 * 1024
        let scaled = physicalMemoryBytes / 40
        return Int(min(maxBudget, max(minBudget, scaled)))
        #else
        let minBudget: UInt64 = 128 * 1024 * 1024
        let maxBudget: UInt64 = 512 * 1024 * 1024
        let scaled = physicalMemoryBytes / 32
        return Int(min(maxBudget, max(minBudget, scaled)))
        #endif
    }

    private let thumbnailCache = NSCache<NSString, CGImageBox>()
    private let previewCache = NSCache<NSString, CGImageBox>()
    // One explicitly requested sensor bitmap may exceed the entire preview
    // budget. Keep at most one such image, still evictable on memory pressure.
    private let oversizedRAW = NSCache<NSString, CGImageBox>()
    private let previewCacheDelegate = PreviewCacheEvictionDelegate()
    private let configLock = NSLock()
    private var _totalCostLimitBytes: Int
    private var _countLimit: Int
    private var memoryPressureObserver: MemoryPressureObserver?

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

    public init(
        totalCostLimitBytes: Int = DecodedImageCache.defaultTotalCostLimitBytes,
        countLimit: Int = 50
    ) {
        self._totalCostLimitBytes = totalCostLimitBytes
        self._countLimit = countLimit
        thumbnailCache.name = "com.pickture.DecodedImageCache.thumbnails"
        previewCache.name = "com.pickture.DecodedImageCache.previews"
        previewCache.delegate = previewCacheDelegate
        oversizedRAW.countLimit = 1
        oversizedRAW.delegate = previewCacheDelegate
        applyLimitsLocked()
        self.memoryPressureObserver = MemoryPressureObserver { [weak self] in
            self?.handleMemoryPressure()
        }
    }

    public func addFullRAWEvictionObserver(_ handler: @escaping @Sendable (String) -> Void) -> UUID {
        previewCacheDelegate.addObserver(handler)
    }

    public func removeFullRAWEvictionObserver(_ id: UUID) {
        previewCacheDelegate.removeObserver(id)
    }

    internal func handleMemoryPressure() {
        clear()
        if self === Self.shared {
            MetalDownsampler.clearCaches()
        }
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
        if key.contains("#fullraw#"), let large = oversizedRAW.object(forKey: nsKey) {
            return large.image
        }
        if Self.isHighResolutionKey(key) {
            return previewCache.object(forKey: nsKey)?.image ?? thumbnailCache.object(forKey: nsKey)?.image
        } else {
            return thumbnailCache.object(forKey: nsKey)?.image ?? previewCache.object(forKey: nsKey)?.image
        }
    }

    public func setImage(_ image: CGImage, forKey key: String) {
        let cost = self.cost(for: image)
        let nsKey = key as NSString
        let box = CGImageBox(key: key, image: image)
        let isHighRes = Self.isHighResolutionKey(key) || max(image.width, image.height) > Self.highResDimensionThreshold
        if key.contains("#fullraw#") {
            if cost > previewCache.totalCostLimit {
                previewCache.removeObject(forKey: nsKey)
                oversizedRAW.setObject(box, forKey: nsKey, cost: cost)
                return
            }
            oversizedRAW.removeObject(forKey: nsKey)
        }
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
        oversizedRAW.removeObject(forKey: nsKey)
        thumbnailCache.removeObject(forKey: nsKey)
        previewCache.removeObject(forKey: nsKey)
    }

    public func clear() {
        oversizedRAW.removeAllObjects()
        thumbnailCache.removeAllObjects()
        previewCache.removeAllObjects()
    }

    public func cost(for image: CGImage) -> Int {
        image.bytesPerRow * image.height
    }
}
