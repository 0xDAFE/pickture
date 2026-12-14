import CryptoKit
import Foundation

nonisolated struct MediaCacheEntry: Codable, Hashable, Sendable {
    let key: String
    let fileName: String
    let byteSize: Int64
    var lastAccessedAt: Date
    var accessSequence: UInt64
    var pixelWidth: Int?
    var pixelHeight: Int?

    var aspectRatio: CGFloat? {
        guard let w = pixelWidth, let h = pixelHeight, h > 0 else { return nil }
        return CGFloat(w) / CGFloat(h)
    }

    init(
        key: String,
        fileName: String,
        byteSize: Int64,
        lastAccessedAt: Date = Date(),
        accessSequence: UInt64 = 0,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil
    ) {
        self.key = key
        self.fileName = fileName
        self.byteSize = byteSize
        self.lastAccessedAt = lastAccessedAt
        self.accessSequence = accessSequence
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

/// Thread-safe background cache actor managing thumbnail/preview disk storage,
/// SHA-256 key hashing, indexed LRU byte-quota eviction, and SQLite index interactions off @MainActor.
actor MediaCache {
    nonisolated static let minUserQuotaBytes: Int64 = 250 * 1_024 * 1_024       // 250 MB
    nonisolated static let maxUserQuotaBytes: Int64 = 20 * 1_024 * 1_024 * 1_024 // 20 GB
    nonisolated static let defaultQuotaBytes: Int64 = 2 * 1_024 * 1_024 * 1_024  // 2 GB

    nonisolated static let quotaPresetsBytes: [(label: String, bytes: Int64)] = [
        ("250 MB", 250 * 1_024 * 1_024),
        ("500 MB", 500 * 1_024 * 1_024),
        ("1 GB", 1 * 1_024 * 1_024 * 1_024),
        ("2 GB", 2 * 1_024 * 1_024 * 1_024),
        ("5 GB", 5 * 1_024 * 1_024 * 1_024),
        ("10 GB", 10 * 1_024 * 1_024 * 1_024),
        ("20 GB", 20 * 1_024 * 1_024 * 1_024)
    ]

    nonisolated let cacheDirectoryURL: URL
    nonisolated let indexFileURL: URL
    private let db: SQLiteMediaCacheIndex

    private(set) var cacheSizeLimitBytes: Int64
    private(set) var totalCachedBytes: Int64
    private(set) var entryCount: Int
    private var nextSequence: UInt64

    private static let maxPendingAccessUpdatesBeforeFlush = 128

    private var pendingAccessUpdates: [String: (lastAccessedAt: Date, accessSequence: UInt64)] = [:]
    private var debouncedPersistTask: Task<Void, Never>? = nil

    init(cacheDirectoryURL: URL, initialLimitBytes: Int64 = MediaCache.defaultQuotaBytes) {
        let standardized = cacheDirectoryURL.standardizedFileURL
        self.cacheDirectoryURL = standardized
        let dbURL = standardized.appendingPathComponent("cache-index.sqlite3")
        self.indexFileURL = dbURL

        try? FileManager.default.createDirectory(at: standardized, withIntermediateDirectories: true)

        let dbIndex = SQLiteMediaCacheIndex(databaseURL: dbURL)
        self.db = dbIndex

        let stats = dbIndex.stats()
        self.entryCount = stats.count
        self.totalCachedBytes = stats.totalBytes

        if let savedLimit = dbIndex.getMetadata(key: "cache_size_limit_bytes"),
           let parsed = Int64(savedLimit) {
            self.cacheSizeLimitBytes = parsed
        } else {
            self.cacheSizeLimitBytes = initialLimitBytes
            dbIndex.setMetadata(key: "cache_size_limit_bytes", value: String(initialLimitBytes))
        }

        if let savedSeq = dbIndex.getMetadata(key: "next_sequence"),
           let parsed = UInt64(savedSeq) {
            self.nextSequence = parsed
        } else {
            self.nextSequence = 1
            dbIndex.setMetadata(key: "next_sequence", value: "1")
        }
    }

    private func lookupEntry(forKey key: String) -> MediaCacheEntry? {
        db.entry(forKey: key)
    }

    private func removeMissingEntry(key: String, byteSize: Int64) {
        db.remove(key: key)
        totalCachedBytes = max(0, totalCachedBytes - byteSize)
        entryCount = max(0, entryCount - 1)
    }

    private func recordReadAccess(forKey key: String) {
        let seq = nextSequenceNumber()
        pendingAccessUpdates[key] = (Date(), seq)
        if pendingAccessUpdates.count >= Self.maxPendingAccessUpdatesBeforeFlush {
            debouncedPersistTask?.cancel()
            debouncedPersistTask = nil
            flushPendingAccessUpdates()
            db.setMetadata(key: "next_sequence", value: String(nextSequence))
        } else {
            scheduleDebouncedPersistIndex()
        }
    }

    @concurrent
    nonisolated func contains(key: String) async -> Bool {
        guard let entry = await lookupEntry(forKey: key) else {
            return false
        }
        let fileURL = cacheDirectoryURL.appendingPathComponent(entry.fileName)
        return await BlockingIOExecutor.run(qos: .userInitiated) {
            FileManager.default.fileExists(atPath: fileURL.path)
        }
    }

    @concurrent
    nonisolated func readData(forKey key: String) async -> Data? {
        guard let entry = await lookupEntry(forKey: key) else {
            return nil
        }
        let fileURL = cacheDirectoryURL.appendingPathComponent(entry.fileName)
        let data: Data? = await BlockingIOExecutor.run(qos: .userInitiated) {
            try? Data(contentsOf: fileURL)
        }
        guard let data else {
            await removeMissingEntry(key: key, byteSize: entry.byteSize)
            return nil
        }
        await recordReadAccess(forKey: key)
        return data
    }

    func batchAspectRatios(keys: [String]) -> [String: CGFloat] {
        db.batchAspectRatios(keys: keys)
    }

    func aspectRatio(forKey key: String) -> CGFloat? {
        db.aspectRatio(forKey: key)
    }

    func recordDimensions(key: String, pixelWidth: Int, pixelHeight: Int) {
        db.updateDimensions(key: key, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
    }

    nonisolated func writeDiskFile(_ data: Data, forKey key: String) -> (fileName: String, byteSize: Int64)? {
        let fileName = Self.safeFileName(forKey: key)
        let fileURL = cacheDirectoryURL.appendingPathComponent(fileName)
        do {
            try FileManager.default.createDirectory(at: cacheDirectoryURL, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            return (fileName, Int64(data.count))
        } catch {
            return nil
        }
    }

    @discardableResult
    func recordEntry(
        key: String,
        fileName: String,
        byteSize: Int64,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil
    ) -> [URL] {
        var urlsToRemove: [URL] = []
        if let existing = db.entry(forKey: key) {
            if existing.fileName != fileName {
                urlsToRemove.append(cacheDirectoryURL.appendingPathComponent(existing.fileName))
            }
            db.remove(key: key)
            totalCachedBytes = max(0, totalCachedBytes - existing.byteSize)
            entryCount = max(0, entryCount - 1)
        }

        let seq = nextSequenceNumber()
        let entry = MediaCacheEntry(
            key: key,
            fileName: fileName,
            byteSize: byteSize,
            lastAccessedAt: Date(),
            accessSequence: seq,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight
        )
        db.insertOrReplace(entry: entry)
        totalCachedBytes += byteSize
        entryCount += 1
        pendingAccessUpdates.removeValue(forKey: key)

        urlsToRemove.append(contentsOf: evictIfNeeded())
        db.setMetadata(key: "next_sequence", value: String(nextSequence))
        return urlsToRemove
    }

    private nonisolated func removeEvictedFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        await BlockingIOExecutor.run(qos: .userInitiated) {
            let fm = FileManager.default
            for url in urls {
                try? fm.removeItem(at: url)
            }
        }
    }

    @concurrent
    nonisolated func storeData(_ data: Data, forKey key: String, pixelWidth: Int? = nil, pixelHeight: Int? = nil) async {
        guard !Task.isCancelled else { return }
        let written: (fileName: String, byteSize: Int64)? = await BlockingIOExecutor.run(qos: .userInitiated) {
            self.writeDiskFile(data, forKey: key)
        }
        guard let (fileName, byteSize) = written else {
            return
        }
        guard !Task.isCancelled else {
            let fileURL = cacheDirectoryURL.appendingPathComponent(fileName)
            await removeEvictedFiles([fileURL])
            return
        }
        let evictedURLs = await recordEntry(key: key, fileName: fileName, byteSize: byteSize, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        await removeEvictedFiles(evictedURLs)
    }

    private func applyNewCacheSizeLimit(_ newLimitBytes: Int64) -> [URL] {
        cacheSizeLimitBytes = max(0, newLimitBytes)
        db.setMetadata(key: "cache_size_limit_bytes", value: String(cacheSizeLimitBytes))
        return evictIfNeeded()
    }

    @concurrent
    nonisolated func setCacheSizeLimitBytes(_ newLimitBytes: Int64) async {
        let evictedURLs = await applyNewCacheSizeLimit(newLimitBytes)
        await removeEvictedFiles(evictedURLs)
    }

    private func clearIndexAndCollectFiles() -> [URL] {
        let fileNames = db.allFileNames()
        let urls = fileNames.map { cacheDirectoryURL.appendingPathComponent($0) }
        db.clearAll()
        pendingAccessUpdates.removeAll()
        totalCachedBytes = 0
        entryCount = 0
        flushIndexImmediately()
        return urls
    }

    @concurrent
    nonisolated func clear() async {
        let urls = await clearIndexAndCollectFiles()
        await removeEvictedFiles(urls)
    }

    func metrics() -> (totalBytes: Int64, limitBytes: Int64, count: Int) {
        (totalCachedBytes, cacheSizeLimitBytes, entryCount)
    }

    private func evictIfNeeded() -> [URL] {
        let limit = cacheSizeLimitBytes
        guard totalCachedBytes > limit else { return [] }
        flushPendingAccessUpdates()

        var evictedURLs: [URL] = []
        while totalCachedBytes > limit {
            let batch = db.fetchOldestEntries(limit: 50)
            if batch.isEmpty { break }
            var keysToRemove: [String] = []
            keysToRemove.reserveCapacity(batch.count)
            for candidate in batch {
                guard totalCachedBytes > limit else { break }
                evictedURLs.append(cacheDirectoryURL.appendingPathComponent(candidate.fileName))
                keysToRemove.append(candidate.key)
                totalCachedBytes = max(0, totalCachedBytes - candidate.byteSize)
                entryCount = max(0, entryCount - 1)
            }
            if !keysToRemove.isEmpty {
                db.removeBatch(keys: keysToRemove)
            } else {
                break
            }
        }
        return evictedURLs
    }

    private func nextSequenceNumber() -> UInt64 {
        let current = nextSequence
        nextSequence += 1
        return current
    }

    func scheduleDebouncedPersistIndex(delayNanoseconds: UInt64 = 1_000_000_000) {
        guard debouncedPersistTask == nil else { return }
        debouncedPersistTask = Task(priority: .userInitiated) { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanoseconds)
            guard !Task.isCancelled, let self else { return }
            await self.finishDebouncedPersist()
        }
    }

    private func finishDebouncedPersist() {
        guard !Task.isCancelled else { return }
        self.debouncedPersistTask = nil
        flushPendingAccessUpdates()
        db.setMetadata(key: "next_sequence", value: String(nextSequence))
    }

    func persistIndex() {
        flushPendingAccessUpdates()
        db.setMetadata(key: "next_sequence", value: String(nextSequence))
        db.setMetadata(key: "cache_size_limit_bytes", value: String(cacheSizeLimitBytes))
        db.checkpointWAL()
    }

    func flushIndexImmediately() {
        debouncedPersistTask?.cancel()
        debouncedPersistTask = nil
        persistIndex()
    }

    private func flushPendingAccessUpdates() {
        guard !pendingAccessUpdates.isEmpty else { return }
        let updates = pendingAccessUpdates.map { (key: $0.key, lastAccessedAt: $0.value.lastAccessedAt, accessSequence: $0.value.accessSequence) }
        db.batchUpdateAccess(updates)
        pendingAccessUpdates.removeAll()
    }

    private static func safeFileName(forKey key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let ext = key.contains("fullraw") ? "full.heic" : "thumb.jpg"
        return "\(hex).\(ext)"
    }
}
