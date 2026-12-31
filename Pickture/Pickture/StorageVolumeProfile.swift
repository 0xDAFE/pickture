import Foundation

/// Storage medium profile governing decoder concurrency, worker limits, and prefetch depth.
public nonisolated enum StorageVolumeProfile: String, CaseIterable, Codable, Sendable {
    case internalSSD
    case removableMedia
    case networkShare

    public var displayName: String {
        switch self {
        case .internalSSD: return "Internal SSD"
        case .removableMedia: return "Removable Media"
        case .networkShare: return "Network Share"
        }
    }

    static var isUnifiedMemoryConstrainedPlatform: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    static func thumbnailWorkers(for profile: StorageVolumeProfile, isUnifiedMemoryConstrained: Bool) -> Int {
        if isUnifiedMemoryConstrained {
            switch profile {
            case .internalSSD: return 3
            case .removableMedia: return 2
            case .networkShare: return 2
            }
        }
        switch profile {
        case .internalSSD: return 6
        case .removableMedia: return 3
        case .networkShare: return 2
        }
    }

    static func heavyDecodePermits(for profile: StorageVolumeProfile, isUnifiedMemoryConstrained: Bool) -> Int {
        if isUnifiedMemoryConstrained {
            switch profile {
            case .internalSSD: return 2
            case .removableMedia: return 1
            case .networkShare: return 1
            }
        }
        switch profile {
        case .internalSSD: return 4
        case .removableMedia: return 2
        case .networkShare: return 1
        }
    }

    // Automatic checks both containers for a camera preview on network shares.
    // Local pairs still open the actual raster file by default.
    var defaultPreviewSource: PreviewSource {
        self == .networkShare ? .automatic : .preferRaster
    }

    public var defaultThumbnailWorkers: Int {
        Self.thumbnailWorkers(for: self, isUnifiedMemoryConstrained: Self.isUnifiedMemoryConstrainedPlatform)
    }

    public var defaultHeavyDecodePermits: Int {
        Self.heavyDecodePermits(for: self, isUnifiedMemoryConstrained: Self.isUnifiedMemoryConstrainedPlatform)
    }

    public var defaultSidecarWriteWorkers: Int {
        switch self {
        case .internalSSD: return 4
        case .removableMedia: return 2
        case .networkShare: return 1
        }
    }

    public var defaultSidecarHydrationWorkers: Int {
        switch self {
        case .internalSSD: return 6
        case .removableMedia: return 3
        case .networkShare: return 2
        }
    }

    public var defaultExifPreloadWorkers: Int {
        switch self {
        case .internalSSD: return 6
        case .removableMedia: return 4
        case .networkShare: return 2
        }
    }

    public var exifPreloadWorkers: Int {
        defaultExifPreloadWorkers
    }

    public func effectiveExifPreloadWorkers(isHighSpeedLAN: Bool) -> Int {
        if self == .networkShare && isHighSpeedLAN { return 4 }
        return defaultExifPreloadWorkers
    }

    public var defaultPrefetchWorkers: (baseline: Int, max: Int) {
        switch self {
        case .internalSSD: return (baseline: 2, max: 6)
        case .removableMedia: return (baseline: 2, max: 3)
        case .networkShare: return (baseline: 1, max: 2)
        }
    }

    public var defaultLookaheadDepth: Int {
        switch self {
        case .internalSSD: return 8
        case .removableMedia: return 4
        case .networkShare: return 3
        }
    }

    public var maxConcurrentThumbnailGenerations: Int {
        defaultThumbnailWorkers
    }

    public var maxConcurrentHeavyDecodes: Int {
        defaultHeavyDecodePermits
    }

    public var prefetchMinWorkers: Int {
        defaultPrefetchWorkers.baseline
    }

    public var prefetchMaxWorkers: Int {
        defaultPrefetchWorkers.max
    }

    public var prefetchLookaheadDepth: Int {
        defaultLookaheadDepth
    }

    public func effectiveThumbnailWorkers(isHighSpeedLAN: Bool) -> Int {
        if self == .networkShare && isHighSpeedLAN {
            return 4
        }
        return defaultThumbnailWorkers
    }

    public func effectiveHeavyDecodes(isHighSpeedLAN: Bool) -> Int {
        if self == .networkShare && isHighSpeedLAN { return 2 }
        return defaultHeavyDecodePermits
    }

    public func effectivePrefetchMinWorkers(isHighSpeedLAN: Bool) -> Int {
        if self == .networkShare && isHighSpeedLAN { return 2 }
        return defaultPrefetchWorkers.baseline
    }

    public func effectivePrefetchMaxWorkers(isHighSpeedLAN: Bool) -> Int {
        if self == .networkShare && isHighSpeedLAN { return 4 }
        return defaultPrefetchWorkers.max
    }

    public func effectivePrefetchLookahead(isHighSpeedLAN: Bool) -> Int {
        if self == .networkShare && isHighSpeedLAN { return 6 }
        return defaultLookaheadDepth
    }

    public func effectiveSidecarHydrationWorkers(isHighSpeedLAN: Bool) -> Int {
        if self == .networkShare && isHighSpeedLAN { return 4 }
        return defaultSidecarHydrationWorkers
    }
}

/// Automatically inspects storage volume attributes (`volumeIsInternalKey`, `volumeIsLocalKey`, etc.)
/// to determine the appropriate StorageVolumeProfile.
public nonisolated struct StorageVolumeDetector {

    public nonisolated struct VolumeAttributes: Sendable {
        public var path: String
        public var volumeIsLocal: Bool?
        public var volumeIsInternal: Bool?
        public var volumeIsRemovable: Bool?
        public var volumeIsEjectable: Bool?
        public var volumeTypeName: String?
        public var volumeURLForRemounting: URL?
        public var volumeMountFromLocation: String?
        public var isUbiquitousItem: Bool?
        public var isFileProviderItem: Bool?

        public init(
            path: String,
            volumeIsLocal: Bool? = nil,
            volumeIsInternal: Bool? = nil,
            volumeIsRemovable: Bool? = nil,
            volumeIsEjectable: Bool? = nil,
            volumeTypeName: String? = nil,
            volumeURLForRemounting: URL? = nil,
            volumeMountFromLocation: String? = nil,
            isUbiquitousItem: Bool? = nil,
            isFileProviderItem: Bool? = nil
        ) {
            self.path = path
            self.volumeIsLocal = volumeIsLocal
            self.volumeIsInternal = volumeIsInternal
            self.volumeIsRemovable = volumeIsRemovable
            self.volumeIsEjectable = volumeIsEjectable
            self.volumeTypeName = volumeTypeName
            self.volumeURLForRemounting = volumeURLForRemounting
            self.volumeMountFromLocation = volumeMountFromLocation
            self.isUbiquitousItem = isUbiquitousItem
            self.isFileProviderItem = isFileProviderItem
        }
    }

    private static func isNetworkFilesystemType(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "smbfs"
            || lower == "nfs"
            || lower == "webdav"
            || lower == "webdavfs"
            || lower == "afpfs"
            || lower == "cifs"
            || lower == "lifs"
            || lower == "sshfs"
            || lower == "macfuse"
            || lower == "osxfuse"
            || lower == "fuse-t"
            || lower == "fusefs"
            || lower.contains("smb")
            || lower.contains("fuse")
    }

    public static func profile(for attributes: VolumeAttributes) -> StorageVolumeProfile {
        // Tier 1: Foundation URLResourceKey & FileProvider OS-contract checks (ADR-0013)
        if let isLocal = attributes.volumeIsLocal, !isLocal {
            return .networkShare
        }
        if attributes.volumeURLForRemounting != nil {
            return .networkShare
        }
        if let typeName = attributes.volumeTypeName, isNetworkFilesystemType(typeName) {
            return .networkShare
        }
        if let mountLocation = attributes.volumeMountFromLocation?.lowercased() {
            if mountLocation.hasPrefix("//") || mountLocation.contains("smb:") || mountLocation.contains("nfs:") || mountLocation.contains("afp:") || mountLocation.contains("cifs:") {
                return .networkShare
            }
        }
        if attributes.isUbiquitousItem == true || attributes.isFileProviderItem == true {
            return .networkShare
        }

        // Fallback: Standard network mount paths (/net/)
        let pathLower = attributes.path.lowercased()
        if pathLower.hasPrefix("/net/") {
            return .networkShare
        }

        // Tier 3: Local hardware classification
        if let isInternal = attributes.volumeIsInternal, isInternal {
            return .internalSSD
        }
        if let isRemovable = attributes.volumeIsRemovable, isRemovable {
            return .removableMedia
        }
        if let isEjectable = attributes.volumeIsEjectable, isEjectable {
            return .removableMedia
        }
        if let isLocal = attributes.volumeIsLocal, isLocal {
            if attributes.path.hasPrefix("/Volumes/") {
                return .removableMedia
            }
            return .internalSSD
        }

        if attributes.path.hasPrefix("/Volumes/") {
            return .removableMedia
        }
        return .internalSSD
    }

    public static func profile(for url: URL) -> StorageVolumeProfile {
        detectProfile(for: url)
    }

    public static func detectProfile(for url: URL) -> StorageVolumeProfile {
        let attrs = queryAttributes(for: url)
        return profile(for: attrs)
    }

    /// Asynchronously detects the storage volume profile off `@MainActor` and off
    /// Swift Concurrency's cooperative thread pool via `BlockingIOExecutor`.
    @concurrent
    public static func detectProfileAsync(for url: URL) async -> StorageVolumeProfile {
        await BlockingIOExecutor.run(qos: .userInitiated) {
            detectProfile(for: url)
        }
    }

    public static func queryAttributes(for url: URL) -> VolumeAttributes {
        let standardized = url.standardizedFileURL
        var attrs = VolumeAttributes(path: standardized.path)

        // Query Foundation resource keys
        if let values = try? standardized.resourceValues(forKeys: [
            .volumeIsInternalKey,
            .volumeIsLocalKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
            .volumeTypeNameKey,
            .volumeURLForRemountingKey,
            .volumeMountFromLocationKey,
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey
        ]) {
            attrs.volumeIsLocal = values.volumeIsLocal
            attrs.volumeIsInternal = values.volumeIsInternal
            attrs.volumeIsRemovable = values.volumeIsRemovable
            attrs.volumeIsEjectable = values.volumeIsEjectable
            attrs.volumeTypeName = values.volumeTypeName
            attrs.volumeURLForRemounting = values.volumeURLForRemounting
            attrs.volumeMountFromLocation = values.volumeMountFromLocation
            attrs.isUbiquitousItem = values.isUbiquitousItem
            if values.ubiquitousItemDownloadingStatus != nil {
                attrs.isFileProviderItem = true
            }
        }

        return attrs
    }
}


/// Thread-safe in-memory LRU cache for session-duration directory file listings (ADR-0009).
/// Avoids repetitive contentsOfDirectory round-trips over network shares during sidecar resolution
/// while bounding total cached directories/URLs and purging under memory pressure.
///
/// - Note: Concurrency Safety Invariant: Marked `@unchecked Sendable` because all mutations, lookups,
///   and clear operations on `entries` and LRU state are protected by an internal `NSLock`.
public nonisolated final class DirectoryListingCache: @unchecked Sendable {
    public static let shared = DirectoryListingCache()

    public static var defaultMaxDirectories: Int {
        #if os(iOS)
        return 512
        #else
        return 2_048
        #endif
    }

    public static var defaultMaxTotalURLs: Int {
        #if os(iOS)
        return 50_000
        #else
        return 200_000
        #endif
    }

    private struct CacheEntry {
        var contents: [URL]
        var lowercasedIndex: [String: URL]
    }

    private let lock = NSLock()
    private let maxDirectories: Int
    private let maxTotalURLs: Int
    private var entries: [URL: CacheEntry] = [:]
    private var totalURLCount: Int = 0
    private let lruOrder = LRUKeyList<URL>()
    private var memoryPressureObserver: MemoryPressureObserver?

    public init(
        maxDirectories: Int = DirectoryListingCache.defaultMaxDirectories,
        maxTotalURLs: Int = DirectoryListingCache.defaultMaxTotalURLs
    ) {
        self.maxDirectories = max(1, maxDirectories)
        self.maxTotalURLs = max(1, maxTotalURLs)
        self.memoryPressureObserver = MemoryPressureObserver { [weak self] in
            self?.clear()
        }
    }

    deinit {
        clear()
    }

    public var cachedDirectoryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    public var cachedTotalURLCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalURLCount
    }

    private func removeEntryLocked(for key: URL) {
        guard let removed = entries.removeValue(forKey: key) else { return }
        totalURLCount = max(0, totalURLCount - removed.contents.count)
        lruOrder.remove(key)
    }

    private func evictLRULocked(preserving preservedKey: URL? = nil, targetMaxTotalURLs: Int? = nil) {
        let urlLimit = targetMaxTotalURLs ?? maxTotalURLs
        while entries.count > maxDirectories || totalURLCount > urlLimit {
            guard let victimKey = lruOrder.popLRU(preserving: preservedKey) else { break }
            if let removed = entries.removeValue(forKey: victimKey) {
                totalURLCount = max(0, totalURLCount - removed.contents.count)
            }
        }
    }

    public func setContents(_ contents: [URL], for directoryURL: URL) {
        let key = directoryURL.standardizedFileURL
        var index: [String: URL] = [:]
        index.reserveCapacity(contents.count)
        for url in contents {
            let lowerName = url.lastPathComponent.lowercased()
            if index[lowerName] == nil {
                index[lowerName] = url
            }
        }
        lock.lock()
        defer { lock.unlock() }
        if contents.count > maxTotalURLs {
            removeEntryLocked(for: key)
            return
        }
        if var existing = entries[key] {
            totalURLCount = max(0, totalURLCount - existing.contents.count)
            existing.contents = contents
            existing.lowercasedIndex = index
            totalURLCount += contents.count
            entries[key] = existing
            lruOrder.touch(key)
        } else {
            lruOrder.touch(key)
            entries[key] = CacheEntry(contents: contents, lowercasedIndex: index)
            totalURLCount += contents.count
        }
        evictLRULocked(preserving: key)
    }

    public func record(directoryURL: URL, contents: [URL]) {
        setContents(contents, for: directoryURL)
    }

    public func store(urls: [URL], for directoryURL: URL) {
        setContents(urls, for: directoryURL)
    }

    public func contents(for directoryURL: URL) -> [URL]? {
        let key = directoryURL.standardizedFileURL
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        lruOrder.touch(key)
        return entry.contents
    }

    /// Atomically inserts `url` into an already-cached directory listing and its
    /// O(1) lowercased filename index under a single lock acquisition (no-op if uncached).
    public func insertURL(_ url: URL, for directoryURL: URL) {
        let key = directoryURL.standardizedFileURL
        let standardizedURL = url.standardizedFileURL
        let lowerName = standardizedURL.lastPathComponent.lowercased()
        lock.lock()
        defer { lock.unlock() }
        guard var existing = entries[key] else { return }
        if existing.lowercasedIndex[lowerName] == nil {
            if totalURLCount + 1 > maxTotalURLs {
                evictLRULocked(preserving: key, targetMaxTotalURLs: maxTotalURLs - 1)
                if totalURLCount + 1 > maxTotalURLs {
                    return
                }
                guard let refreshed = entries[key] else { return }
                existing = refreshed
            }
            existing.contents.append(standardizedURL)
            existing.lowercasedIndex[lowerName] = standardizedURL
            totalURLCount += 1
            entries[key] = existing
            lruOrder.touch(key)
        }
    }

    /// Returns a snapshot of the O(1) lowercased-filename index for `directoryURL`
    /// so batch callers (e.g. `MetadataSyncEngine.initializeMetadata`) perform 1
    /// `standardizedFileURL` + 1 lock per directory instead of per item.
    public func lowercasedIndexSnapshot(for directoryURL: URL) -> [String: URL]? {
        let key = directoryURL.standardizedFileURL
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        lruOrder.touch(key)
        return entry.lowercasedIndex
    }

    /// O(1) lookup by pre-lowercased filename within a cached directory listing.
    public nonisolated func fileURL(namedLowercased lowercasedName: String, in directoryURL: URL) -> URL? {
        let key = directoryURL.standardizedFileURL
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        lruOrder.touch(key)
        return entry.lowercasedIndex[lowercasedName]
    }

    public func findFile(named name: String, in directoryURL: URL) -> URL? {
        fileURL(namedLowercased: name.lowercased(), in: directoryURL)
    }

    public func removeContents(for directoryURL: URL) {
        let key = directoryURL.standardizedFileURL
        lock.lock()
        defer { lock.unlock() }
        removeEntryLocked(for: key)
    }

    public func clear(for directoryURL: URL) {
        removeContents(for: directoryURL)
    }

    /// Removes all cached directory listings at or beneath `rootURL`, leaving unrelated
    /// directories and sibling paths sharing a string prefix (e.g. `/tmp/foo` vs `/tmp/foobar`) untouched.
    public func clear(under rootURL: URL) {
        let rawPath = rootURL.standardizedFileURL.path
        let rootPath = (rawPath.count > 1 && rawPath.hasSuffix("/")) ? String(rawPath.dropLast()) : rawPath
        let rootPrefix = rootPath == "/" ? "/" : (rootPath + "/")

        lock.lock()
        defer { lock.unlock() }
        let keysToRemove = entries.keys.filter { key in
            let path = key.path
            return path == rootPath || path.hasPrefix(rootPrefix)
        }
        for key in keysToRemove {
            removeEntryLocked(for: key)
        }
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        lruOrder.removeAll()
        entries.removeAll()
        totalURLCount = 0
    }
}
