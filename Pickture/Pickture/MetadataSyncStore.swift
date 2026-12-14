import Dispatch
import Foundation
import OSLog
import SQLite3
#if canImport(UIKit)
import UIKit
#endif

nonisolated private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

nonisolated struct MetadataSyncRecord: Codable, Hashable, Sendable {
    var itemID: String
    var metadata: CurationMetadata
    var baseSnapshot: BaseSnapshot?
    var exif: ExifMetadata?
    var syncState: SyncState
    var conflict: MetadataConflict?
    var updatedAt: Date

    init(
        itemID: String,
        metadata: CurationMetadata,
        baseSnapshot: BaseSnapshot? = nil,
        exif: ExifMetadata? = nil,
        syncState: SyncState = .synced,
        conflict: MetadataConflict? = nil,
        updatedAt: Date = Date()
    ) {
        self.itemID = itemID
        self.metadata = metadata
        self.baseSnapshot = baseSnapshot
        self.exif = exif
        self.syncState = syncState
        self.conflict = conflict
        self.updatedAt = updatedAt
    }
}

/// In-memory cache for synchronous, zero-I/O metadata record lookups scoped to active-folder
/// and unsynced records, with LRU eviction for `.synced` entries and memory-pressure purging.
///
/// **Concurrency Safety Invariant**:
/// - `RecordCache` is marked `@unchecked Sendable` because it protects all internal mutable
///   state (`records`, LRU links, `syncedNodes`) via an internal `NSLock` synchronization primitive.
/// - All read and write accesses are strictly guarded by `lock.withLock { ... }`.
/// - Unsynced records (`.pendingWrite`, `.conflicted`, `.syncError`) are never evicted until
///   resolved/synced or explicitly cleared, preserving durability visibility across sessions.
nonisolated private final class RecordCache: @unchecked Sendable {
    private final class LRUNode {
        let key: String
        weak var prev: LRUNode?
        var next: LRUNode?
        init(key: String) { self.key = key }
    }

    private let lock = NSLock()
    private let maxSyncedEntries: Int
    private var records: [String: MetadataSyncRecord] = [:]
    private var syncedNodes: [String: LRUNode] = [:]
    private var head: LRUNode?
    private var tail: LRUNode?

    init(maxSyncedEntries: Int) {
        self.maxSyncedEntries = max(0, maxSyncedEntries)
    }

    deinit {
        lock.withLock {
            clearSyncedLRUNodesLocked()
            records.removeAll()
        }
    }

    private func insertAtHeadLocked(_ node: LRUNode) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil {
            tail = node
        }
    }

    private func unlinkLocked(_ node: LRUNode) {
        let prev = node.prev
        let next = node.next
        if let prev {
            prev.next = next
        } else {
            head = next
        }
        if let next {
            next.prev = prev
        } else {
            tail = prev
        }
        node.prev = nil
        node.next = nil
    }

    private func touchSyncedLocked(_ id: String) {
        if let existing = syncedNodes[id] {
            guard head !== existing else { return }
            unlinkLocked(existing)
            insertAtHeadLocked(existing)
        } else {
            let node = LRUNode(key: id)
            syncedNodes[id] = node
            insertAtHeadLocked(node)
        }
    }

    private func removeSyncedNodeLocked(_ id: String) {
        guard let node = syncedNodes.removeValue(forKey: id) else { return }
        unlinkLocked(node)
    }

    private func clearSyncedLRUNodesLocked() {
        var cursor = head
        while let node = cursor {
            let next = node.next
            node.prev = nil
            node.next = nil
            cursor = next
        }
        head = nil
        tail = nil
        syncedNodes.removeAll()
    }

    private func evictSyncedOverflowLocked(preserving preservedID: String? = nil) {
        while syncedNodes.count > maxSyncedEntries {
            var candidate = tail
            while let node = candidate, node.key == preservedID {
                candidate = node.prev
            }
            guard let victim = candidate else { break }
            removeSyncedNodeLocked(victim.key)
            records.removeValue(forKey: victim.key)
        }
    }

    private func storeLocked(_ id: String, record: MetadataSyncRecord) {
        records[id] = record
        if record.syncState == .synced {
            if maxSyncedEntries == 0 {
                removeSyncedNodeLocked(id)
                records.removeValue(forKey: id)
            } else {
                touchSyncedLocked(id)
                evictSyncedOverflowLocked(preserving: id)
            }
        } else {
            removeSyncedNodeLocked(id)
        }
    }

    var totalCount: Int {
        lock.withLock { records.count }
    }

    var syncedCount: Int {
        lock.withLock { syncedNodes.count }
    }

    func get(_ id: String) -> MetadataSyncRecord? {
        lock.withLock {
            guard let rec = records[id] else { return nil }
            if rec.syncState == .synced {
                touchSyncedLocked(id)
            }
            return rec
        }
    }

    func getBatch(_ ids: [String]) -> (found: [String: MetadataSyncRecord], missing: [String]) {
        lock.withLock {
            var found: [String: MetadataSyncRecord] = [:]
            found.reserveCapacity(ids.count)
            var missing: [String] = []
            for id in ids {
                if let rec = records[id] {
                    found[id] = rec
                    if rec.syncState == .synced {
                        touchSyncedLocked(id)
                    }
                } else {
                    missing.append(id)
                }
            }
            return (found, missing)
        }
    }

    func getAll() -> [String: MetadataSyncRecord] {
        lock.withLock { records }
    }

    func set(_ id: String, record: MetadataSyncRecord) {
        lock.withLock {
            storeLocked(id, record: record)
        }
    }

    func setLoadedBatch(_ loaded: [String: MetadataSyncRecord]) {
        guard !loaded.isEmpty else { return }
        lock.withLock {
            for (id, rec) in loaded where records[id] == nil {
                storeLocked(id, record: rec)
            }
        }
    }

    func setAll(_ newRecords: [String: MetadataSyncRecord]) {
        lock.withLock {
            clearSyncedLRUNodesLocked()
            records = newRecords
            for (id, rec) in newRecords where rec.syncState == .synced {
                if maxSyncedEntries == 0 {
                    records.removeValue(forKey: id)
                } else {
                    touchSyncedLocked(id)
                }
            }
            evictSyncedOverflowLocked()
        }
    }

    @discardableResult
    func updateIfExists(_ id: String, mutate: (inout MetadataSyncRecord) -> Void) -> Bool {
        lock.withLock {
            guard var existing = records[id] else { return false }
            mutate(&existing)
            storeLocked(id, record: existing)
            return true
        }
    }

    func evictSynced() {
        lock.withLock {
            for key in syncedNodes.keys {
                records.removeValue(forKey: key)
            }
            clearSyncedLRUNodesLocked()
        }
    }

    func removeAll() {
        lock.withLock {
            clearSyncedLRUNodesLocked()
            records.removeAll()
        }
    }
}

actor MetadataSyncStore {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.pickture", category: "sync")

    nonisolated static var defaultMaxCachedSyncedEntries: Int {
        #if os(iOS)
        return 15_000
        #else
        return 50_000
        #endif
    }

    let storeDirectoryURL: URL
    let databaseURL: URL
    /// **Concurrency Safety Invariant**:
    /// - Protected by `dbLock` for all SQLite C API calls (including `deinit` close and `nonisolated` scoped reads).
    /// - `dbLock` is never nested with `RecordCache.lock` and is never held across `await`.
    private nonisolated let dbLock = NSLock()
    private nonisolated(unsafe) var db: OpaquePointer?
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()

    nonisolated private let cache: RecordCache
    private nonisolated(unsafe) var memoryWarningObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var memoryPressureSource: (any DispatchSourceMemoryPressure)?

    init(
        storeDirectoryURL: URL,
        maxCachedSyncedEntries: Int = MetadataSyncStore.defaultMaxCachedSyncedEntries
    ) {
        let standardized = storeDirectoryURL.standardizedFileURL
        self.storeDirectoryURL = standardized
        self.databaseURL = standardized.appendingPathComponent("sync-store.sqlite")
        let recordCache = RecordCache(maxSyncedEntries: maxCachedSyncedEntries)
        self.cache = recordCache

        // Requirement 4: Any legacy sync-journal.json must be cleaned up on initial startup
        let legacyJournalURL = standardized.appendingPathComponent("sync-journal.json")
        if FileManager.default.fileExists(atPath: legacyJournalURL.path) {
            try? FileManager.default.removeItem(at: legacyJournalURL)
        }

        try? FileManager.default.createDirectory(at: standardized, withIntermediateDirectories: true)

        var rawDB: OpaquePointer?
        if sqlite3_open_v2(databaseURL.path, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            let errorMsg = rawDB.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            Self.logger.error("Failed to open SQLite sync store at \(self.databaseURL.path, privacy: .public): \(errorMsg, privacy: .public)")
            if let rawDB {
                sqlite3_close_v2(rawDB)
            }
            rawDB = nil
        }

        // Requirement 1: WAL mode, PRAGMA synchronous = NORMAL, single-row ACID transactions
        Self.configureDatabase(rawDB)
        Self.createSchema(rawDB)

        let initialUnsynced = Self.loadUnsyncedRecords(from: rawDB)
        recordCache.setAll(initialUnsynced)

        self.db = rawDB

        #if canImport(UIKit)
        self.memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak recordCache] _ in
            recordCache?.evictSynced()
        }
        #endif

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        source.setEventHandler { [weak recordCache] in
            recordCache?.evictSynced()
        }
        source.resume()
        self.memoryPressureSource = source
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        dbLock.withLock {
            if let db {
                sqlite3_close_v2(db)
                self.db = nil
            }
        }
    }

    private static func execute(sql: String, on db: OpaquePointer?) {
        guard let db else { return }
        var errorMessage: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errorMessage) != SQLITE_OK {
            if let errorMessage {
                let message = String(cString: errorMessage)
                Self.logger.error("SQLite exec error (\(sql, privacy: .public)): \(message, privacy: .public)")
                sqlite3_free(errorMessage)
            }
        }
    }

    private static func configureDatabase(_ db: OpaquePointer?) {
        execute(sql: "PRAGMA journal_mode = WAL;", on: db)
        execute(sql: "PRAGMA synchronous = NORMAL;", on: db)
    }

    private static func createSchema(_ db: OpaquePointer?) {
        execute(sql: """
        CREATE TABLE IF NOT EXISTS sync_records (
            item_id TEXT PRIMARY KEY,
            metadata TEXT NOT NULL,
            base_snapshot TEXT,
            exif TEXT,
            sync_state TEXT NOT NULL,
            conflict TEXT,
            updated_at REAL NOT NULL
        );
        """, on: db)
    }

    private func execute(_ sql: String) {
        dbLock.withLock {
            Self.execute(sql: sql, on: db)
        }
    }

    private enum SQLParam {
        case text(String)
        case real(Double)
        case null
    }

    private func executeStatement(_ sql: String, params: [SQLParam]) {
        dbLock.withLock {
            guard let db else { return }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                let errorMsg = String(cString: sqlite3_errmsg(db))
                Self.logger.error("SQLite prepare error: \(errorMsg, privacy: .public) for sql: \(sql, privacy: .public)")
                return
            }
            defer { sqlite3_finalize(stmt) }

            for (index, param) in params.enumerated() {
                let col = Int32(index + 1)
                switch param {
                case .text(let str):
                    sqlite3_bind_text(stmt, col, (str as NSString).utf8String, -1, SQLITE_TRANSIENT)
                case .real(let val):
                    sqlite3_bind_double(stmt, col, val)
                case .null:
                    sqlite3_bind_null(stmt, col)
                }
            }

            if sqlite3_step(stmt) != SQLITE_DONE {
                let errorMsg = String(cString: sqlite3_errmsg(db))
                Self.logger.error("SQLite step error: \(errorMsg, privacy: .public) for sql: \(sql, privacy: .public)")
            }
        }
    }

    private static func parseRecord(from stmt: OpaquePointer, decoder: JSONDecoder) -> MetadataSyncRecord? {
        guard let itemIDPtr = sqlite3_column_text(stmt, 0),
              let metadataPtr = sqlite3_column_text(stmt, 1),
              let syncStatePtr = sqlite3_column_text(stmt, 4) else {
            return nil
        }

        let itemID = String(cString: itemIDPtr)
        let metadataString = String(cString: metadataPtr)
        let syncStateString = String(cString: syncStatePtr)
        let updatedAtTime = sqlite3_column_double(stmt, 6)

        guard let metadataData = metadataString.data(using: .utf8),
              let metadata = try? decoder.decode(CurationMetadata.self, from: metadataData) else {
            return nil
        }

        let baseSnapshot: BaseSnapshot? = {
            guard let ptr = sqlite3_column_text(stmt, 2) else { return nil }
            let str = String(cString: ptr)
            guard let data = str.data(using: .utf8) else { return nil }
            return try? decoder.decode(BaseSnapshot.self, from: data)
        }()

        let exif: ExifMetadata? = {
            guard let ptr = sqlite3_column_text(stmt, 3) else { return nil }
            let str = String(cString: ptr)
            guard let data = str.data(using: .utf8) else { return nil }
            return try? decoder.decode(ExifMetadata.self, from: data)
        }()

        let conflict: MetadataConflict? = {
            guard let ptr = sqlite3_column_text(stmt, 5) else { return nil }
            let str = String(cString: ptr)
            guard let data = str.data(using: .utf8) else { return nil }
            return try? decoder.decode(MetadataConflict.self, from: data)
        }()

        let syncState = SyncState(rawValue: syncStateString) ?? .synced
        let updatedAt = Date(timeIntervalSince1970: updatedAtTime)

        return MetadataSyncRecord(
            itemID: itemID,
            metadata: metadata,
            baseSnapshot: baseSnapshot,
            exif: exif,
            syncState: syncState,
            conflict: conflict,
            updatedAt: updatedAt
        )
    }

    private static func loadUnsyncedRecords(from db: OpaquePointer?) -> [String: MetadataSyncRecord] {
        guard let db else { return [:] }
        let sql = """
        SELECT item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at
        FROM sync_records
        WHERE sync_state IN ('pendingWrite', 'conflicted', 'syncError');
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
        defer { sqlite3_finalize(stmt) }

        let decoder = JSONDecoder()
        var loaded: [String: MetadataSyncRecord] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let record = parseRecord(from: stmt, decoder: decoder) {
                loaded[record.itemID] = record
            }
        }
        return loaded
    }

    private nonisolated func queryRecordLocked(for itemID: String, decoder: JSONDecoder) -> MetadataSyncRecord? {
        guard let db else { return nil }
        let sql = "SELECT item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at FROM sync_records WHERE item_id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (itemID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Self.parseRecord(from: stmt, decoder: decoder)
    }

    private nonisolated func queryRecordsLocked(for itemIDs: [String], decoder: JSONDecoder) -> [String: MetadataSyncRecord] {
        guard let db, !itemIDs.isEmpty else { return [:] }
        var loaded: [String: MetadataSyncRecord] = [:]
        let chunkSize = 500
        var start = 0
        while start < itemIDs.count {
            let end = min(itemIDs.count, start + chunkSize)
            let chunk = itemIDs[start..<end]
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let sql = """
            SELECT item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at
            FROM sync_records
            WHERE item_id IN (\(placeholders));
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                for (offset, id) in chunk.enumerated() {
                    sqlite3_bind_text(stmt, Int32(offset + 1), (id as NSString).utf8String, -1, SQLITE_TRANSIENT)
                }
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let record = Self.parseRecord(from: stmt, decoder: decoder) {
                        loaded[record.itemID] = record
                    }
                }
            }
            start = end
        }
        return loaded
    }

    private nonisolated func loadRecordsFromSQLite(for itemIDs: [String]) -> [String: MetadataSyncRecord] {
        guard !itemIDs.isEmpty else { return [:] }
        let decoder = JSONDecoder()
        return dbLock.withLock {
            queryRecordsLocked(for: itemIDs, decoder: decoder)
        }
    }

    private nonisolated func loadRecordFromSQLite(for itemID: String) -> MetadataSyncRecord? {
        let decoder = JSONDecoder()
        return dbLock.withLock {
            queryRecordLocked(for: itemID, decoder: decoder)
        }
    }

    private func encodeJSON<T: Encodable>(_ value: T) -> String? {
        guard let data = try? jsonEncoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Synchronous In-Memory Zero-I/O & Scoped Cache Mirrors

    nonisolated var cachedRecordCount: Int {
        cache.totalCount
    }

    nonisolated var cachedSyncedRecordCount: Int {
        cache.syncedCount
    }

    nonisolated func cachedRecord(for itemID: String) -> MetadataSyncRecord? {
        cache.get(itemID)
    }

    nonisolated func allCachedRecords() -> [String: MetadataSyncRecord] {
        cache.getAll()
    }

    /// Returns cached records for `itemIDs`, fetching only cache-missed IDs from SQLite
    /// and caching them in `RecordCache` (bounded by `maxCachedSyncedEntries`).
    nonisolated func cachedOrLoadedRecords(for itemIDs: [String]) -> [String: MetadataSyncRecord] {
        guard !itemIDs.isEmpty else { return [:] }
        var (found, missing) = cache.getBatch(itemIDs)
        guard !missing.isEmpty else { return found }

        let loaded = loadRecordsFromSQLite(for: missing)
        if !loaded.isEmpty {
            cache.setLoadedBatch(loaded)
            for (id, record) in loaded {
                found[id] = record
            }
        }
        return found
    }

    /// Loads and caches all SQLite records whose `item_id` resides under `folderURL`.
    nonisolated func loadActiveFolderRecords(under folderURL: URL) -> [String: MetadataSyncRecord] {
        let rawPath = folderURL.standardizedFileURL.path
        let folderPath = (rawPath.count > 1 && rawPath.hasSuffix("/")) ? String(rawPath.dropLast()) : rawPath
        let escapedPrefix = (folderPath == "/" ? "/" : (folderPath + "/"))
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_") + "%"

        let decoder = JSONDecoder()
        let loaded: [String: MetadataSyncRecord] = dbLock.withLock {
            guard let db else { return [:] }
            let sql = """
            SELECT item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at
            FROM sync_records
            WHERE item_id = ?1 OR item_id LIKE ?2 ESCAPE '\\';
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return [:]
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, (folderPath as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, (escapedPrefix as NSString).utf8String, -1, SQLITE_TRANSIENT)

            var result: [String: MetadataSyncRecord] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let record = Self.parseRecord(from: stmt, decoder: decoder) {
                    result[record.itemID] = record
                }
            }
            return result
        }

        if !loaded.isEmpty {
            cache.setLoadedBatch(loaded)
        }
        return loaded
    }

    nonisolated func evictSyncedRecords() {
        cache.evictSynced()
    }

    // MARK: - Actor-Isolated SQLite Queries

    func record(for itemID: String) -> MetadataSyncRecord? {
        let queried: (hasDB: Bool, record: MetadataSyncRecord?) = dbLock.withLock {
            guard db != nil else { return (false, nil) }
            return (true, queryRecordLocked(for: itemID, decoder: jsonDecoder))
        }
        return queried.hasDB ? queried.record : cache.get(itemID)
    }

    func allRecords() -> [String: MetadataSyncRecord] {
        let queried: [String: MetadataSyncRecord]? = dbLock.withLock {
            guard let db else { return nil }
            let sql = "SELECT item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at FROM sync_records;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return nil
            }
            defer { sqlite3_finalize(stmt) }
            var result: [String: MetadataSyncRecord] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let record = Self.parseRecord(from: stmt, decoder: jsonDecoder) {
                    result[record.itemID] = record
                }
            }
            return result
        }
        return queried ?? cache.getAll()
    }

    private func existingRecordForMerge(itemID: String) -> MetadataSyncRecord? {
        if let cached = cache.get(itemID) {
            return cached
        }
        return loadRecordFromSQLite(for: itemID)
    }

    // MARK: - Sub-Millisecond Point Writes (Requirement 2)

    func stagePendingWrite(_ metadata: CurationMetadata, baseSnapshot: BaseSnapshot? = nil, for itemID: String) {
        let now = Date()
        let existing = existingRecordForMerge(itemID: itemID)
        let resolvedBase = baseSnapshot ?? existing?.baseSnapshot

        let metaJSON = encodeJSON(metadata) ?? "{}"
        let baseJSON = resolvedBase.flatMap { encodeJSON($0) }

        let sql = """
        INSERT INTO sync_records (item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at)
        VALUES (?1, ?2, ?3, NULL, 'pendingWrite', NULL, ?4)
        ON CONFLICT(item_id) DO UPDATE SET
            metadata = excluded.metadata,
            base_snapshot = COALESCE(excluded.base_snapshot, sync_records.base_snapshot),
            sync_state = 'pendingWrite',
            conflict = NULL,
            updated_at = excluded.updated_at;
        """

        executeStatement(sql, params: [
            .text(itemID),
            .text(metaJSON),
            baseJSON.map { .text($0) } ?? .null,
            .real(now.timeIntervalSince1970)
        ])

        let updated = MetadataSyncRecord(
            itemID: itemID,
            metadata: metadata,
            baseSnapshot: resolvedBase,
            exif: existing?.exif,
            syncState: .pendingWrite,
            conflict: nil,
            updatedAt: now
        )
        cache.set(itemID, record: updated)
    }

    func recordBaseSnapshot(_ snapshot: BaseSnapshot, exif: ExifMetadata? = nil, for itemID: String) {
        let now = Date()
        let existing = existingRecordForMerge(itemID: itemID)
        let mergedExif = exif ?? existing?.exif

        let metaJSON = encodeJSON(snapshot.metadata) ?? "{}"
        let baseJSON = encodeJSON(snapshot) ?? "{}"
        let exifJSON = mergedExif.flatMap { encodeJSON($0) }

        let sql = """
        INSERT INTO sync_records (item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at)
        VALUES (?1, ?2, ?3, ?4, 'synced', NULL, ?5)
        ON CONFLICT(item_id) DO UPDATE SET
            base_snapshot = excluded.base_snapshot,
            exif = COALESCE(excluded.exif, sync_records.exif),
            metadata = CASE WHEN sync_records.sync_state NOT IN ('pendingWrite', 'conflicted') THEN excluded.metadata ELSE sync_records.metadata END,
            sync_state = CASE WHEN sync_records.sync_state NOT IN ('pendingWrite', 'conflicted') THEN 'synced' ELSE sync_records.sync_state END,
            conflict = CASE WHEN sync_records.sync_state NOT IN ('pendingWrite', 'conflicted') THEN NULL ELSE sync_records.conflict END,
            updated_at = excluded.updated_at;
        """

        executeStatement(sql, params: [
            .text(itemID),
            .text(metaJSON),
            .text(baseJSON),
            exifJSON.map { .text($0) } ?? .null,
            .real(now.timeIntervalSince1970)
        ])

        let updated: MetadataSyncRecord
        if var rec = existing {
            rec.baseSnapshot = snapshot
            if let exif {
                rec.exif = exif
            }
            if rec.syncState != .pendingWrite && rec.syncState != .conflicted {
                rec.metadata = snapshot.metadata
                rec.syncState = .synced
                rec.conflict = nil
            }
            rec.updatedAt = now
            updated = rec
        } else {
            updated = MetadataSyncRecord(
                itemID: itemID,
                metadata: snapshot.metadata,
                baseSnapshot: snapshot,
                exif: exif,
                syncState: .synced,
                conflict: nil,
                updatedAt: now
            )
        }
        cache.set(itemID, record: updated)
    }

    func recordExif(_ exif: ExifMetadata, for itemID: String) {
        let now = Date()
        let existing = existingRecordForMerge(itemID: itemID)
        let mergedExif = existing?.exif?.supplementing(with: exif) ?? exif

        let exifJSON = encodeJSON(mergedExif) ?? "{}"
        let defaultMetaJSON = encodeJSON(CurationMetadata()) ?? "{}"

        let sql = """
        INSERT INTO sync_records (item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at)
        VALUES (?1, ?2, NULL, ?3, 'synced', NULL, ?4)
        ON CONFLICT(item_id) DO UPDATE SET
            exif = excluded.exif,
            updated_at = excluded.updated_at;
        """

        executeStatement(sql, params: [
            .text(itemID),
            .text(defaultMetaJSON),
            .text(exifJSON),
            .real(now.timeIntervalSince1970)
        ])

        let updated: MetadataSyncRecord
        if var rec = existing {
            rec.exif = mergedExif
            rec.updatedAt = now
            updated = rec
        } else {
            updated = MetadataSyncRecord(
                itemID: itemID,
                metadata: CurationMetadata(),
                exif: exif,
                syncState: .synced,
                updatedAt: now
            )
        }
        cache.set(itemID, record: updated)
    }

    func updateSyncState(_ syncState: SyncState, for itemID: String, conflict: MetadataConflict? = nil) {
        let now = Date()
        let conflictJSON = conflict.flatMap { encodeJSON($0) }

        let sql = "UPDATE sync_records SET sync_state = ?1, conflict = ?2, updated_at = ?3 WHERE item_id = ?4;"

        executeStatement(sql, params: [
            .text(syncState.rawValue),
            conflictJSON.map { .text($0) } ?? .null,
            .real(now.timeIntervalSince1970),
            .text(itemID)
        ])

        if !cache.updateIfExists(itemID, mutate: { rec in
            rec.syncState = syncState
            rec.conflict = conflict
            rec.updatedAt = now
        }) {
            if var loaded = loadRecordFromSQLite(for: itemID) {
                loaded.syncState = syncState
                loaded.conflict = conflict
                loaded.updatedAt = now
                cache.set(itemID, record: loaded)
            }
        }
    }

    private func upsertSyncedRecord(
        itemID: String,
        metadata: CurationMetadata,
        baseSnapshot: BaseSnapshot,
        now: Date = Date()
    ) {
        let existing = existingRecordForMerge(itemID: itemID)

        let metaJSON = encodeJSON(metadata) ?? "{}"
        let baseJSON = encodeJSON(baseSnapshot) ?? "{}"

        let sql = """
        INSERT INTO sync_records (item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at)
        VALUES (?1, ?2, ?3, NULL, 'synced', NULL, ?4)
        ON CONFLICT(item_id) DO UPDATE SET
            metadata = excluded.metadata,
            base_snapshot = excluded.base_snapshot,
            sync_state = 'synced',
            conflict = NULL,
            updated_at = excluded.updated_at;
        """

        executeStatement(sql, params: [
            .text(itemID),
            .text(metaJSON),
            .text(baseJSON),
            .real(now.timeIntervalSince1970)
        ])

        let updated = MetadataSyncRecord(
            itemID: itemID,
            metadata: metadata,
            baseSnapshot: baseSnapshot,
            exif: existing?.exif,
            syncState: .synced,
            conflict: nil,
            updatedAt: now
        )
        cache.set(itemID, record: updated)
    }

    func markSynced(for itemID: String, baseSnapshot: BaseSnapshot) {
        upsertSyncedRecord(itemID: itemID, metadata: baseSnapshot.metadata, baseSnapshot: baseSnapshot)
    }

    func recordConflict(_ conflict: MetadataConflict, for itemID: String) {
        let now = Date()
        let existing = existingRecordForMerge(itemID: itemID)

        let metaJSON = encodeJSON(conflict.local) ?? "{}"
        let conflictJSON = encodeJSON(conflict) ?? "{}"
        let baseSnapshot = conflict.base.map { BaseSnapshot(metadata: $0, fileDigest: "") }
        let baseJSON = baseSnapshot.flatMap { encodeJSON($0) }

        let sql = """
        INSERT INTO sync_records (item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at)
        VALUES (?1, ?2, ?3, NULL, 'conflicted', ?4, ?5)
        ON CONFLICT(item_id) DO UPDATE SET
            sync_state = 'conflicted',
            conflict = excluded.conflict,
            updated_at = excluded.updated_at;
        """

        executeStatement(sql, params: [
            .text(itemID),
            .text(metaJSON),
            baseJSON.map { .text($0) } ?? .null,
            .text(conflictJSON),
            .real(now.timeIntervalSince1970)
        ])

        let updated: MetadataSyncRecord
        if var rec = existing {
            rec.syncState = .conflicted
            rec.conflict = conflict
            rec.updatedAt = now
            updated = rec
        } else {
            updated = MetadataSyncRecord(
                itemID: itemID,
                metadata: conflict.local,
                baseSnapshot: baseSnapshot,
                exif: nil,
                syncState: .conflicted,
                conflict: conflict,
                updatedAt: now
            )
        }
        cache.set(itemID, record: updated)
    }

    func resolveConflict(for itemID: String, resolvedMetadata: CurationMetadata, newBaseSnapshot: BaseSnapshot) {
        upsertSyncedRecord(itemID: itemID, metadata: resolvedMetadata, baseSnapshot: newBaseSnapshot)
    }

    // MARK: - Batched SQLite Transactions

    func recordBaseSnapshotBatch(_ entries: [(itemID: String, snapshot: BaseSnapshot, exif: ExifMetadata?)]) {
        guard !entries.isEmpty else { return }
        let now = Date()
        let nowTimestamp = now.timeIntervalSince1970

        var existingByID = cachedOrLoadedRecords(for: entries.map(\.itemID))
        var encodedRows: [(itemID: String, metaJSON: String, baseJSON: String, exifJSON: String?, updatedRecord: MetadataSyncRecord)] = []
        encodedRows.reserveCapacity(entries.count)

        for entry in entries {
            let existing = existingByID[entry.itemID]
            let mergedExif = entry.exif ?? existing?.exif
            let metaJSON = encodeJSON(entry.snapshot.metadata) ?? "{}"
            let baseJSON = encodeJSON(entry.snapshot) ?? "{}"
            let exifJSON = mergedExif.flatMap { encodeJSON($0) }

            let updated: MetadataSyncRecord
            if var rec = existing {
                rec.baseSnapshot = entry.snapshot
                if let exif = entry.exif {
                    rec.exif = exif
                }
                if rec.syncState != .pendingWrite && rec.syncState != .conflicted {
                    rec.metadata = entry.snapshot.metadata
                    rec.syncState = .synced
                    rec.conflict = nil
                }
                rec.updatedAt = now
                updated = rec
            } else {
                updated = MetadataSyncRecord(
                    itemID: entry.itemID,
                    metadata: entry.snapshot.metadata,
                    baseSnapshot: entry.snapshot,
                    exif: entry.exif,
                    syncState: .synced,
                    conflict: nil,
                    updatedAt: now
                )
            }
            existingByID[entry.itemID] = updated
            encodedRows.append((entry.itemID, metaJSON, baseJSON, exifJSON, updated))
        }

        dbLock.withLock {
            guard let db else { return }
            let sql = """
            INSERT INTO sync_records (item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at)
            VALUES (?1, ?2, ?3, ?4, 'synced', NULL, ?5)
            ON CONFLICT(item_id) DO UPDATE SET
                base_snapshot = excluded.base_snapshot,
                exif = COALESCE(excluded.exif, sync_records.exif),
                metadata = CASE WHEN sync_records.sync_state NOT IN ('pendingWrite', 'conflicted') THEN excluded.metadata ELSE sync_records.metadata END,
                sync_state = CASE WHEN sync_records.sync_state NOT IN ('pendingWrite', 'conflicted') THEN 'synced' ELSE sync_records.sync_state END,
                conflict = CASE WHEN sync_records.sync_state NOT IN ('pendingWrite', 'conflicted') THEN NULL ELSE sync_records.conflict END,
                updated_at = excluded.updated_at;
            """
            var stmt: OpaquePointer?
            Self.execute(sql: "BEGIN IMMEDIATE TRANSACTION;", on: db)
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                for row in encodedRows {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_text(stmt, 1, (row.itemID as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, (row.metaJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 3, (row.baseJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    if let exifJSON = row.exifJSON {
                        sqlite3_bind_text(stmt, 4, (exifJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    } else {
                        sqlite3_bind_null(stmt, 4)
                    }
                    sqlite3_bind_double(stmt, 5, nowTimestamp)

                    if sqlite3_step(stmt) != SQLITE_DONE {
                        let errorMsg = String(cString: sqlite3_errmsg(db))
                        Self.logger.error("SQLite batch step error: \(errorMsg, privacy: .public)")
                    }
                }
            }
            Self.execute(sql: "COMMIT;", on: db)
        }

        for row in encodedRows {
            cache.set(row.itemID, record: row.updatedRecord)
        }
    }

    func recordExifBatch(_ entries: [(itemID: String, exif: ExifMetadata)]) {
        guard !entries.isEmpty else { return }
        let now = Date()
        let nowTimestamp = now.timeIntervalSince1970
        let defaultMetaJSON = encodeJSON(CurationMetadata()) ?? "{}"

        var existingByID = cachedOrLoadedRecords(for: entries.map(\.itemID))
        var encodedRows: [(itemID: String, exifJSON: String, updatedRecord: MetadataSyncRecord)] = []
        encodedRows.reserveCapacity(entries.count)

        for entry in entries {
            let existing = existingByID[entry.itemID]
            let mergedExif = existing?.exif?.supplementing(with: entry.exif) ?? entry.exif
            let exifJSON = encodeJSON(mergedExif) ?? "{}"
            let updated: MetadataSyncRecord
            if var rec = existing {
                rec.exif = mergedExif
                rec.updatedAt = now
                updated = rec
            } else {
                updated = MetadataSyncRecord(
                    itemID: entry.itemID,
                    metadata: CurationMetadata(),
                    exif: mergedExif,
                    syncState: .synced,
                    updatedAt: now
                )
            }
            existingByID[entry.itemID] = updated
            encodedRows.append((entry.itemID, exifJSON, updated))
        }

        dbLock.withLock {
            guard let db else { return }
            let sql = """
            INSERT INTO sync_records (item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at)
            VALUES (?1, ?2, NULL, ?3, 'synced', NULL, ?4)
            ON CONFLICT(item_id) DO UPDATE SET
                exif = excluded.exif,
                updated_at = excluded.updated_at;
            """
            var stmt: OpaquePointer?
            Self.execute(sql: "BEGIN IMMEDIATE TRANSACTION;", on: db)
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                for row in encodedRows {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_text(stmt, 1, (row.itemID as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, (defaultMetaJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 3, (row.exifJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_double(stmt, 4, nowTimestamp)

                    if sqlite3_step(stmt) != SQLITE_DONE {
                        let errorMsg = String(cString: sqlite3_errmsg(db))
                        Self.logger.error("SQLite batch EXIF step error: \(errorMsg, privacy: .public)")
                    }
                }
            }
            Self.execute(sql: "COMMIT;", on: db)
        }

        for row in encodedRows {
            cache.set(row.itemID, record: row.updatedRecord)
        }
    }

    func updateSyncStateBatch(_ entries: [(itemID: String, syncState: SyncState, conflict: MetadataConflict?)]) {
        guard !entries.isEmpty else { return }
        let now = Date()
        let nowTimestamp = now.timeIntervalSince1970

        let encodedEntries: [(itemID: String, syncState: SyncState, conflict: MetadataConflict?, conflictJSON: String?)] = entries.map { entry in
            (entry.itemID, entry.syncState, entry.conflict, entry.conflict.flatMap { encodeJSON($0) })
        }

        dbLock.withLock {
            guard let db else { return }
            let sql = "UPDATE sync_records SET sync_state = ?1, conflict = ?2, updated_at = ?3 WHERE item_id = ?4;"
            var stmt: OpaquePointer?
            Self.execute(sql: "BEGIN IMMEDIATE TRANSACTION;", on: db)
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                for entry in encodedEntries {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_text(stmt, 1, (entry.syncState.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    if let conflictJSON = entry.conflictJSON {
                        sqlite3_bind_text(stmt, 2, (conflictJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    } else {
                        sqlite3_bind_null(stmt, 2)
                    }
                    sqlite3_bind_double(stmt, 3, nowTimestamp)
                    sqlite3_bind_text(stmt, 4, (entry.itemID as NSString).utf8String, -1, SQLITE_TRANSIENT)

                    if sqlite3_step(stmt) != SQLITE_DONE {
                        let errorMsg = String(cString: sqlite3_errmsg(db))
                        Self.logger.error("SQLite batch syncState step error: \(errorMsg, privacy: .public)")
                    }
                }
            }
            Self.execute(sql: "COMMIT;", on: db)
        }

        let missingFromCache = encodedEntries.filter { entry in
            !cache.updateIfExists(entry.itemID) { rec in
                rec.syncState = entry.syncState
                rec.conflict = entry.conflict
                rec.updatedAt = now
            }
        }
        if !missingFromCache.isEmpty {
            let loaded = loadRecordsFromSQLite(for: missingFromCache.map(\.itemID))
            for entry in missingFromCache {
                if var rec = loaded[entry.itemID] {
                    rec.syncState = entry.syncState
                    rec.conflict = entry.conflict
                    rec.updatedAt = now
                    cache.set(entry.itemID, record: rec)
                }
            }
        }
    }

    func reset() {
        execute("DELETE FROM sync_records;")
        execute("PRAGMA wal_checkpoint(TRUNCATE);")
        cache.removeAll()
    }

    func clear() {
        reset()
    }
}
