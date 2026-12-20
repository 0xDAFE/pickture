import CoreGraphics
import Foundation
import os

nonisolated enum FullRAWFailure: Error, Sendable {
    case insufficientMemory
    case unavailable
}

/// A single byte budget across thumbnails, previews and full-resolution images.
/// All mutable storage and LRU lists are protected by lock. Observers run unlocked.
public nonisolated final class DecodedImageCache: @unchecked Sendable {
    public static let shared = DecodedImageCache()
    public static let defaultTotalCostLimitBytes = recommendedMemoryBudgetBytes()

    public static func recommendedMemoryBudgetBytes(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        #if os(iOS)
        // Reported physical RAM can be slightly below the advertised capacity.
        let gib = UInt64(1024 * 1024 * 1024)
        let mib = switch physicalMemoryBytes {
        case ..<(5 * gib): 256
        case ..<(7 * gib): 320
        case ..<(11 * gib): 384
        default: 512
        }
        return mib * 1024 * 1024
        #else
        return Int(min(512 * 1024 * 1024, max(128 * 1024 * 1024, physicalMemoryBytes / 32)))
        #endif
    }

    private let availableMemoryBytes: @Sendable () -> Int
    private let lock = NSLock()
    private var images: [String: CGImage] = [:]
    private let usage = LRUKeyList<String>()
    private let previews = LRUKeyList<String>()
    private let thumbnails = LRUKeyList<String>()
    // Cache and canvas may hold the very same bitmap. Charge its rows once.
    private var references: [ObjectIdentifier: Int] = [:]
    private var bytes = 0
    private var reservedBytes = 0
    private var pendingDecodeBytes = 0
    private var budget: Int
    private var capacity: Int
    private var observers: [UUID: @Sendable (String) -> Void] = [:]
    private var memoryPressureObserver: MemoryPressureObserver?

    public var totalCostLimitBytes: Int {
        get { lock.withLock { budget } }
        set { update { budget = max(0, newValue) } }
    }

    public var countLimit: Int {
        get { lock.withLock { capacity } }
        set { update { capacity = max(0, newValue) } }
    }

    public init(
        totalCostLimitBytes: Int = DecodedImageCache.defaultTotalCostLimitBytes,
        countLimit: Int = 50,
        availableMemoryBytes: (@Sendable () -> Int)? = nil
    ) {
        self.availableMemoryBytes = availableMemoryBytes ?? Self.memoryHeadroom
        budget = max(0, totalCostLimitBytes)
        capacity = max(0, countLimit)
        memoryPressureObserver = MemoryPressureObserver { [weak self] in
            self?.handleMemoryPressure()
        }
    }

    private static func memoryHeadroom() -> Int {
        #if os(iOS) && !targetEnvironment(simulator)
        return os_proc_available_memory()
        #else
        // macOS has no per-process iOS memory limit. Estimate reclaimable
        // memory from free and inactive pages without counting swap.
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return Int(ProcessInfo.processInfo.physicalMemory / 4) }
        return (Int(stats.free_count) + Int(stats.inactive_count)) * Int(getpagesize())
        #endif
    }

    /// Reserve the output before rendering. Scratch space is a conservative
    /// estimate, not part of the persistent cache budget.
    func withFullRAWBudget(
        width: Int, height: Int, demosaicing: Bool, render: () -> CGImage?
    ) throws -> DisplayImage? {
        let margin = 64 * 1024 * 1024
        let buffers = demosaicing ? 3 : 2
        guard width > 0, height > 0, width <= (Int.max - margin) / buffers / 4 / height else {
            throw FullRAWFailure.unavailable
        }
        let output = width * height * 4
        let required = output * buffers
        var admitted = false
        update {
            guard pendingDecodeBytes <= Int.max - margin - required else { return }
            pendingDecodeBytes += required
            reservedBytes += output
            admitted = true
        }
        guard admitted else { throw FullRAWFailure.insufficientMemory }
        var image: CGImage?
        defer {
            // Transfer the reservation directly to the bitmap, including
            // during encoding and delivery to all waiting views.
            update {
                pendingDecodeBytes -= required
                reservedBytes -= output
                if let image { retainCost(image) }
            }
        }
        func hasHeadroom() -> Bool {
            availableMemoryBytes() >= lock.withLock { pendingDecodeBytes + margin }
        }
        if !hasHeadroom() {
            clear()
            guard hasHeadroom() else { throw FullRAWFailure.insufficientMemory }
        }
        image = render()
        return image.map { DisplayImage($0, cache: self) }
    }

    public func addFullRAWEvictionObserver(_ handler: @escaping @Sendable (String) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return id
    }

    public func removeFullRAWEvictionObserver(_ id: UUID) {
        _ = lock.withLock { observers.removeValue(forKey: id) }
    }

    internal func handleMemoryPressure() {
        clear()
        if self === Self.shared { MetalDownsampler.clearCaches() }
    }

    private func touch(_ key: String, image: CGImage) {
        usage.touch(key)
        if key.contains("#preview#") || key.contains("#fullraw#") || max(image.width, image.height) > 512 {
            previews.touch(key)
        } else {
            thumbnails.touch(key)
        }
    }

    nonisolated final class DisplayImage: Sendable {
        let image: CGImage
        private let cache: DecodedImageCache

        fileprivate init(_ image: CGImage, cache: DecodedImageCache) {
            self.image = image
            self.cache = cache
        }

        deinit { cache.update { cache.releaseCost(image) } }
    }

    func holdForDisplay(_ image: CGImage) -> DisplayImage {
        update { retainCost(image) }
        return DisplayImage(image, cache: self)
    }

    private func retainCost(_ image: CGImage) {
        let id = ObjectIdentifier(image)
        if references[id] == nil { bytes += cost(for: image) }
        references[id, default: 0] += 1
    }

    private func releaseCost(_ image: CGImage) {
        let id = ObjectIdentifier(image)
        guard let count = references[id] else { return }
        if count > 1 {
            references[id] = count - 1
        } else {
            references.removeValue(forKey: id)
            bytes -= cost(for: image)
        }
    }

    public func image(forKey key: String) -> CGImage? {
        lock.withLock {
            guard let image = images[key] else { return nil }
            touch(key, image: image)
            return image
        }
    }

    public func setImage(_ image: CGImage, forKey key: String) {
        update {
            if images[key] === image {
                touch(key, image: image)
                return
            }
            discard(key)
            let size = cost(for: image)
            guard size <= budget else { return }
            images[key] = image
            retainCost(image)
            touch(key, image: image)
        }
    }

    public func removeImage(forKey key: String) {
        update { discard(key) }
    }

    public func clear() {
        update {
            while let key = usage.popLRU() { discard(key) }
        }
    }

    public func cost(for image: CGImage) -> Int {
        image.bytesPerRow * image.height
    }

    private var evictedRAWKeys: [String] = []

    private func discard(_ key: String) {
        guard let image = images.removeValue(forKey: key) else { return }
        usage.remove(key)
        previews.remove(key)
        thumbnails.remove(key)
        releaseCost(image)
        if key.contains("#fullraw#") { evictedRAWKeys.append(key) }
    }

    private func update(_ change: () -> Void) {
        lock.lock()
        change()
        // Keep the independent count ceilings for cheap thumbnails and
        // prefetch, but let both classes borrow all available bytes.
        if capacity > 0 {
            while previews.count > capacity, let key = previews.popLRU() { discard(key) }
            let thumbnailLimit = max(500, min(capacity, Int.max / 10) * 10)
            while thumbnails.count > thumbnailLimit, let key = thumbnails.popLRU() { discard(key) }
        }
        while bytes > budget - reservedBytes, let key = usage.popLRU() { discard(key) }
        let evicted = evictedRAWKeys
        evictedRAWKeys = []
        let handlers = observers
        lock.unlock()
        for key in evicted {
            for notify in handlers.values { notify(key) }
        }
    }
}
