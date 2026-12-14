import CoreGraphics
import Dispatch
import Foundation
#if canImport(UIKit)
import UIKit
#endif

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
    private let configLock = NSLock()
    private var _totalCostLimitBytes: Int
    private var _countLimit: Int
    private nonisolated(unsafe) var memoryWarningObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var memoryPressureSource: (any DispatchSourceMemoryPressure)?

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
        applyLimitsLocked()
        setupMemoryPressureObservers()
    }

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        memoryPressureSource?.cancel()
    }

    private func setupMemoryPressureObservers() {
        #if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleMemoryPressure()
        }
        #endif

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            self?.handleMemoryPressure()
        }
        source.resume()
        memoryPressureSource = source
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
