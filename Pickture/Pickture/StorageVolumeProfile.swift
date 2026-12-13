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

    public var defaultThumbnailWorkers: Int {
        switch self {
        case .internalSSD: return 6
        case .removableMedia: return 3
        case .networkShare: return 2
        }
    }

    public var defaultHeavyDecodePermits: Int {
        switch self {
        case .internalSSD: return 4
        case .removableMedia: return 2
        case .networkShare: return 1
        }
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
        if self == .networkShare && isHighSpeedLAN { return 4 }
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

#if canImport(Darwin)
import Darwin
#endif

/// Automatically inspects storage volume attributes (`volumeIsInternalKey`, `volumeIsLocalKey`, etc.)
/// and Darwin statfs to determine the appropriate StorageVolumeProfile.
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
        public var statfsIsLocal: Bool?
        public var statfsFSTypeName: String?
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
            statfsIsLocal: Bool? = nil,
            statfsFSTypeName: String? = nil,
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
            self.statfsIsLocal = statfsIsLocal
            self.statfsFSTypeName = statfsFSTypeName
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

        // Tier 2: Darwin POSIX statfs checks
        if let statfsLocal = attributes.statfsIsLocal, !statfsLocal {
            return .networkShare
        }
        if let fsName = attributes.statfsFSTypeName, isNetworkFilesystemType(fsName) {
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

        // Query Darwin statfs
        #if canImport(Darwin)
        var stat = statfs()
        if standardized.path.withCString({ statfs($0, &stat) }) == 0 {
            attrs.statfsIsLocal = (stat.f_flags & UInt32(MNT_LOCAL)) != 0
            let fsTypeName = withUnsafePointer(to: &stat.f_fstypename) { ptr in
                String(cString: UnsafeRawPointer(ptr).assumingMemoryBound(to: CChar.self))
            }
            attrs.statfsFSTypeName = fsTypeName
        }
        #endif

        return attrs
    }
}


/// Thread-safe in-memory cache for session-duration directory file listings (ADR-0009).
/// Avoids repetitive contentsOfDirectory round-trips over network shares during sidecar resolution.
///
/// - Note: Concurrency Safety Invariant: Marked `@unchecked Sendable` because all mutations, lookups,
///   and clear operations on `listings` are protected by an internal `NSLock`.
public nonisolated final class DirectoryListingCache: @unchecked Sendable {
    public static let shared = DirectoryListingCache()

    private let lock = NSLock()
    private var listings: [URL: [URL]] = [:]
    private var lowercasedIndex: [URL: [String: URL]] = [:]

    public init() {}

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
        listings[key] = contents
        lowercasedIndex[key] = index
    }

    public func record(directoryURL: URL, contents: [URL]) {
        setContents(contents, for: directoryURL)
    }

    public func store(urls: [URL], for directoryURL: URL) {
        setContents(urls, for: directoryURL)
    }

    public func contents(for directoryURL: URL) -> [URL]? {
        lock.lock()
        defer { lock.unlock() }
        return listings[directoryURL.standardizedFileURL]
    }

    /// Atomically inserts `url` into an already-cached directory listing and its
    /// O(1) lowercased filename index under a single lock acquisition (no-op if uncached).
    public func insertURL(_ url: URL, for directoryURL: URL) {
        let key = directoryURL.standardizedFileURL
        let standardizedURL = url.standardizedFileURL
        let lowerName = standardizedURL.lastPathComponent.lowercased()
        lock.lock()
        defer { lock.unlock() }
        guard var existing = listings[key] else { return }
        if lowercasedIndex[key]?[lowerName] == nil {
            existing.append(standardizedURL)
            listings[key] = existing
            lowercasedIndex[key, default: [:]][lowerName] = standardizedURL
        }
    }

    /// Returns a snapshot of the O(1) lowercased-filename index for `directoryURL`
    /// so batch callers (e.g. `MetadataSyncEngine.initializeMetadata`) perform 1
    /// `standardizedFileURL` + 1 lock per directory instead of per item.
    public func lowercasedIndexSnapshot(for directoryURL: URL) -> [String: URL]? {
        let key = directoryURL.standardizedFileURL
        lock.lock()
        defer { lock.unlock() }
        return lowercasedIndex[key]
    }

    /// O(1) lookup by pre-lowercased filename within a cached directory listing.
    public nonisolated func fileURL(namedLowercased lowercasedName: String, in directoryURL: URL) -> URL? {
        let key = directoryURL.standardizedFileURL
        lock.lock()
        defer { lock.unlock() }
        return lowercasedIndex[key]?[lowercasedName]
    }

    public func findFile(named name: String, in directoryURL: URL) -> URL? {
        fileURL(namedLowercased: name.lowercased(), in: directoryURL)
    }

    public func removeContents(for directoryURL: URL) {
        let key = directoryURL.standardizedFileURL
        lock.lock()
        defer { lock.unlock() }
        listings.removeValue(forKey: key)
        lowercasedIndex.removeValue(forKey: key)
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
        let keysToRemove = listings.keys.filter { key in
            let path = key.path
            return path == rootPath || path.hasPrefix(rootPrefix)
        }
        for key in keysToRemove {
            listings.removeValue(forKey: key)
            lowercasedIndex.removeValue(forKey: key)
        }
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        listings.removeAll()
        lowercasedIndex.removeAll()
    }
}
