import Foundation
import OSLog
import SQLite3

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

/// In-memory cache for synchronous, zero-I/O metadata record lookups across actor boundaries.
///
/// **Concurrency Safety Invariant**:
/// - `RecordCache` is marked `@unchecked Sendable` because it protects its internal mutable
///   state (`records: [String: MetadataSyncRecord]`) via an internal `NSLock` synchronization primitive.
/// - All read and write accesses (`get`, `getAll`, `set`, `setAll`, `updateIfExists`, `removeAll`)
///   are strictly guarded by `lock.withLock { ... }`, preventing data races across concurrent callers.
/// - The contained `MetadataSyncRecord` value instances are immutable snapshot copies at the point
///   of reading and writing, ensuring no aliased mutable memory escapes lock protection.
///
/// **Follow-Up Removal Plan**:
/// - Once the Swift standard library / Foundation stabilizes non-blocking synchronous reader actors
///   or synchronized types (e.g. `OSAllocatedUnfairLock` or `Synchronization.Mutex` when minimum deployment
///   targets permit), migrate `RecordCache` to `Mutex<[String: MetadataSyncRecord]>` to replace
///   `@unchecked Sendable` with standard library compile-time concurrency checking.
nonisolated private final class RecordCache: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [String: MetadataSyncRecord] = [:]

    func get(_ id: String) -> MetadataSyncRecord? {
        lock.withLock { records[id] }
    }

    func getAll() -> [String: MetadataSyncRecord] {
        lock.withLock { records }
    }

    func set(_ id: String, record: MetadataSyncRecord) {
        lock.withLock { records[id] = record }
    }

    func setAll(_ newRecords: [String: MetadataSyncRecord]) {
        lock.withLock { records = newRecords }
    }

    func updateIfExists(_ id: String, mutate: (inout MetadataSyncRecord) -> Void) {
        lock.withLock {
            if var existing = records[id] {
                mutate(&existing)
                records[id] = existing
            }
        }
    }

    func removeAll() {
        lock.withLock { records.removeAll() }
    }

    func mutateAll(_ body: (inout [String: MetadataSyncRecord]) -> Void) {
        lock.withLock {
            body(&records)
        }
    }
}

actor MetadataSyncStore {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.pickture", category: "sync")
    let storeDirectoryURL: URL
    let databaseURL: URL
    /// **Concurrency Safety Invariant**:
    /// - Marked `nonisolated(unsafe)` solely to allow `sqlite3_close_v2(db)` cleanup during actor `deinit`.
    /// - In Swift 6 (SE-0371), actor `deinit` is nonisolated, and accessing a property with non-Sendable type
    ///   `OpaquePointer?` without `nonisolated(unsafe)` produces a compile error.
    /// - All reads, mutations, and statement executions on `db` occur strictly within actor-isolated methods
    ///   or during synchronous initialization, ensuring no concurrent access occurs during the actor's lifetime.
    ///
    /// **Follow-Up Removal Plan**:
    /// - When Swift Concurrency introduces isolated deinitializers or standard library wrappers for C opaque pointers
    ///   (such as a synchronized pointer wrapper or Sendable `OpaquePointer` conformance), replace `nonisolated(unsafe)`
    ///   with an isolated `deinit` or managed pointer type.
    private nonisolated(unsafe) var db: OpaquePointer?
    private let jsonEncoder = JSONEncoder()
    private let jsonDecoder = JSONDecoder()

    nonisolated private let cache = RecordCache()

    init(storeDirectoryURL: URL) {
        let standardized = storeDirectoryURL.standardizedFileURL
        self.storeDirectoryURL = standardized
        self.databaseURL = standardized.appendingPathComponent("sync-store.sqlite")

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
        }

        // Requirement 1: WAL mode, PRAGMA synchronous = NORMAL, single-row ACID transactions
        Self.configureDatabase(rawDB)
        Self.createSchema(rawDB)

        let initialRecords = Self.loadInitialRecords(from: rawDB)
        cache.setAll(initialRecords)

        self.db = rawDB
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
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
        Self.execute(sql: sql, on: db)
    }

    private enum SQLParam {
        case text(String)
        case real(Double)
        case null
    }

    private func executeStatement(_ sql: String, params: [SQLParam]) {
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

    private static func loadInitialRecords(from db: OpaquePointer?) -> [String: MetadataSyncRecord] {
        guard let db else { return [:] }
        let sql = "SELECT item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at FROM sync_records;"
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

    private func encodeJSON<T: Encodable>(_ value: T) -> String? {
        guard let data = try? jsonEncoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Synchronous In-Memory Zero-I/O Mirrors

    nonisolated func cachedRecord(for itemID: String) -> MetadataSyncRecord? {
        cache.get(itemID)
    }

    nonisolated func allCachedRecords() -> [String: MetadataSyncRecord] {
        cache.getAll()
    }

    // MARK: - Actor-Isolated SQLite Queries

    func record(for itemID: String) -> MetadataSyncRecord? {
        guard let db else {
            return cache.get(itemID)
        }
        let sql = "SELECT item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at FROM sync_records WHERE item_id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return cache.get(itemID)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (itemID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Self.parseRecord(from: stmt, decoder: jsonDecoder)
    }

    func allRecords() -> [String: MetadataSyncRecord] {
        guard let db else {
            return cache.getAll()
        }
        let sql = "SELECT item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at FROM sync_records;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return cache.getAll()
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

    // MARK: - Sub-Millisecond Point Writes (Requirement 2)

    func stagePendingWrite(_ metadata: CurationMetadata, baseSnapshot: BaseSnapshot? = nil, for itemID: String) {
        let now = Date()
        let existing = cache.get(itemID)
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
        let existing = cache.get(itemID)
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
        let existing = cache.get(itemID)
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

        cache.updateIfExists(itemID) { rec in
            rec.syncState = syncState
            rec.conflict = conflict
            rec.updatedAt = now
        }
    }

    private func upsertSyncedRecord(
        itemID: String,
        metadata: CurationMetadata,
        baseSnapshot: BaseSnapshot,
        now: Date = Date()
    ) {
        let existing = cache.get(itemID)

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
        let existing = cache.get(itemID)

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

        if let db {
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
            execute("BEGIN IMMEDIATE TRANSACTION;")
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                for entry in entries {
                    let existing = cache.get(entry.itemID)
                    let mergedExif = entry.exif ?? existing?.exif
                    let metaJSON = encodeJSON(entry.snapshot.metadata) ?? "{}"
                    let baseJSON = encodeJSON(entry.snapshot) ?? "{}"
                    let exifJSON = mergedExif.flatMap { encodeJSON($0) }

                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_text(stmt, 1, (entry.itemID as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 2, (metaJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_text(stmt, 3, (baseJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    if let exifJSON {
                        sqlite3_bind_text(stmt, 4, (exifJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    } else {
                        sqlite3_bind_null(stmt, 4)
                    }
                    sqlite3_bind_double(stmt, 5, nowTimestamp)

                    if sqlite3_step(stmt) != SQLITE_DONE {
                        let errorMsg = String(cString: sqlite3_errmsg(db))
                        print("SQLite batch step error: \(errorMsg)")
                    }
                }
            }
            execute("COMMIT;")
        }

        cache.mutateAll { records in
            for entry in entries {
                if var rec = records[entry.itemID] {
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
                    records[entry.itemID] = rec
                } else {
                    records[entry.itemID] = MetadataSyncRecord(
                        itemID: entry.itemID,
                        metadata: entry.snapshot.metadata,
                        baseSnapshot: entry.snapshot,
                        exif: entry.exif,
                        syncState: .synced,
                        conflict: nil,
                        updatedAt: now
                    )
                }
            }
        }
    }

    func recordExifBatch(_ entries: [(itemID: String, exif: ExifMetadata)]) {
        guard !entries.isEmpty else { return }
        let now = Date()
        let nowTimestamp = now.timeIntervalSince1970
        let defaultMetaJSON = encodeJSON(CurationMetadata()) ?? "{}"

        // Pre-merge EXIF against cached records in a single lock pass
        var mergedPairs: [(itemID: String, exif: ExifMetadata)] = []
        mergedPairs.reserveCapacity(entries.count)
        cache.mutateAll { records in
            for entry in entries {
                let existing = records[entry.itemID]
                let mergedExif = existing?.exif?.supplementing(with: entry.exif) ?? entry.exif
                mergedPairs.append((entry.itemID, mergedExif))
                if var rec = existing {
                    rec.exif = mergedExif
                    rec.updatedAt = now
                    records[entry.itemID] = rec
                } else {
                    records[entry.itemID] = MetadataSyncRecord(
                        itemID: entry.itemID,
                        metadata: CurationMetadata(),
                        exif: mergedExif,
                        syncState: .synced,
                        updatedAt: now
                    )
                }
            }
        }

        guard let db else { return }
        let sql = """
        INSERT INTO sync_records (item_id, metadata, base_snapshot, exif, sync_state, conflict, updated_at)
        VALUES (?1, ?2, NULL, ?3, 'synced', NULL, ?4)
        ON CONFLICT(item_id) DO UPDATE SET
            exif = excluded.exif,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        execute("BEGIN IMMEDIATE TRANSACTION;")
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            for (itemID, mergedExif) in mergedPairs {
                let exifJSON = encodeJSON(mergedExif) ?? "{}"
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, (itemID as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, (defaultMetaJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, (exifJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 4, nowTimestamp)

                if sqlite3_step(stmt) != SQLITE_DONE {
                    let errorMsg = String(cString: sqlite3_errmsg(db))
                    print("SQLite batch EXIF step error: \(errorMsg)")
                }
            }
        }
        execute("COMMIT;")
    }

    func updateSyncStateBatch(_ entries: [(itemID: String, syncState: SyncState, conflict: MetadataConflict?)]) {
        guard !entries.isEmpty else { return }
        let now = Date()
        let nowTimestamp = now.timeIntervalSince1970

        if let db {
            let sql = "UPDATE sync_records SET sync_state = ?1, conflict = ?2, updated_at = ?3 WHERE item_id = ?4;"
            var stmt: OpaquePointer?
            execute("BEGIN IMMEDIATE TRANSACTION;")
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                for entry in entries {
                    let conflictJSON = entry.conflict.flatMap { encodeJSON($0) }
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    sqlite3_bind_text(stmt, 1, (entry.syncState.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    if let conflictJSON {
                        sqlite3_bind_text(stmt, 2, (conflictJSON as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    } else {
                        sqlite3_bind_null(stmt, 2)
                    }
                    sqlite3_bind_double(stmt, 3, nowTimestamp)
                    sqlite3_bind_text(stmt, 4, (entry.itemID as NSString).utf8String, -1, SQLITE_TRANSIENT)

                    if sqlite3_step(stmt) != SQLITE_DONE {
                        let errorMsg = String(cString: sqlite3_errmsg(db))
                        print("SQLite batch syncState step error: \(errorMsg)")
                    }
                }
            }
            execute("COMMIT;")
        }

        cache.mutateAll { records in
            for entry in entries {
                if var rec = records[entry.itemID] {
                    rec.syncState = entry.syncState
                    rec.conflict = entry.conflict
                    rec.updatedAt = now
                    records[entry.itemID] = rec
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
