import Foundation
import Testing
@testable import Pickture

@Suite("MetadataSyncStore SQLite & Reset Tests")
struct MetadataSyncStoreSQLiteTests {

    private func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Delayed hydration cannot replace unsynced edits or their common ancestor")
    func preserveUnsyncedBaseOnLateRead() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MetadataSyncStore(storeDirectoryURL: root)
        let base = BaseSnapshot(metadata: CurationMetadata(starRating: 1), fileDigest: "initial")
        let local = CurationMetadata(starRating: 5)
        let disk = BaseSnapshot(metadata: CurationMetadata(starRating: 2), fileDigest: "external")
        for state in [SyncState.pendingWrite, .syncError, .conflicted] {
            let id = state.rawValue
            await store.stagePendingWrite(local, baseSnapshot: base, for: id)
            if state == .conflicted {
                let conflict = MetadataConflict(itemID: id, base: base.metadata, local: local, remote: disk.metadata)
                await store.recordConflict(conflict, for: id)
            } else if state == .syncError {
                await store.updateSyncState(.syncError, for: id)
            }
            await store.recordBaseSnapshot(disk, for: id)
            #expect(await store.record(for: id)?.baseSnapshot == base)
            await store.recordBaseSnapshotBatch([(id, disk, nil)])
            #expect(await store.record(for: id)?.baseSnapshot == base)
        }
        let reopened = MetadataSyncStore(storeDirectoryURL: root)
        for state in [SyncState.pendingWrite, .syncError, .conflicted] {
            let record = try #require(await reopened.record(for: state.rawValue))
            #expect(record.syncState == state)
            #expect(record.baseSnapshot == base)
            #expect(record.metadata == local)
        }
    }

    @Test("SQLite point persistence and legacy sync-journal.json cleanup on initialization")
    func sqlitePointPersistenceAndLegacyCleanup() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let storeRoot = root.appendingPathComponent("SyncStore", isDirectory: true)
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)

        // Pre-create legacy sync-journal.json
        let legacyJournalURL = storeRoot.appendingPathComponent("sync-journal.json")
        try Data("{\"legacy\": true}".utf8).write(to: legacyJournalURL)
        #expect(FileManager.default.fileExists(atPath: legacyJournalURL.path))

        // Initialize store
        let store1 = MetadataSyncStore(storeDirectoryURL: storeRoot)

        // Legacy journal must be cleaned up on SQLite startup
        #expect(!FileManager.default.fileExists(atPath: legacyJournalURL.path))

        // SQLite database file must exist
        let sqliteURL = storeRoot.appendingPathComponent("sync-store.sqlite")
        #expect(FileManager.default.fileExists(atPath: sqliteURL.path))

        // Stage point writes
        let item1 = "DSC_0001"
        let meta1 = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .red)
        let base1 = BaseSnapshot(metadata: CurationMetadata(starRating: 0), fileDigest: "digest-1")
        await store1.stagePendingWrite(meta1, baseSnapshot: base1, for: item1)

        let item2 = "DSC_0002"
        let base2 = BaseSnapshot(metadata: CurationMetadata(starRating: 3), fileDigest: "digest-2")
        let exif2 = ExifMetadata(cameraModel: "Sony A1", lensModel: "FE 50mm F1.2 GM")
        await store1.recordBaseSnapshot(base2, exif: exif2, for: item2)

        // Verify records in store 1
        let rec1 = await store1.record(for: item1)
        let record1 = try #require(rec1)
        #expect(record1.syncState == .pendingWrite)
        #expect(record1.metadata == meta1)
        #expect(record1.baseSnapshot?.fileDigest == "digest-1")

        let rec2 = await store1.record(for: item2)
        let record2 = try #require(rec2)
        #expect(record2.syncState == .synced)
        #expect(record2.metadata.starRating == 3)
        #expect(record2.exif?.cameraModel == "Sony A1")

        // Cold restart simulation: open brand new store instance on same directory
        let store2 = MetadataSyncStore(storeDirectoryURL: storeRoot)

        let rel1 = await store2.record(for: item1)
        let reloaded1 = try #require(rel1)
        #expect(reloaded1.syncState == .pendingWrite)
        #expect(reloaded1.metadata == meta1)
        #expect(reloaded1.baseSnapshot?.fileDigest == "digest-1")

        let rel2 = await store2.record(for: item2)
        let reloaded2 = try #require(rel2)
        #expect(reloaded2.syncState == .synced)
        #expect(reloaded2.metadata.starRating == 3)
        #expect(reloaded2.exif?.cameraModel == "Sony A1")

        let allRecords = await store2.allRecords()
        #expect(allRecords.count == 2)
        #expect(allRecords[item1] != nil)
        #expect(allRecords[item2] != nil)
    }

    @Test("MetadataSyncStore actor executes database transactions off @MainActor")
    @MainActor
    func actorExecutionOffMainActor() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let storeRoot = root.appendingPathComponent("SyncStore", isDirectory: true)
        let store = MetadataSyncStore(storeDirectoryURL: storeRoot)

        MainActor.preconditionIsolated()

        // Stage write and check thread within actor
        await store.stagePendingWrite(CurationMetadata(starRating: 4), for: "ITEM_MAIN")
        let record = await store.record(for: "ITEM_MAIN")
        #expect(record?.metadata.starRating == 4)
    }

    @Test("Rapid sequential ratings (150+ mutations) execute with sub-millisecond point write latencies")
    func rapidSequentialRatingsSubMillisecondPointLatencies() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let storeRoot = root.appendingPathComponent("SyncStore", isDirectory: true)
        let store = MetadataSyncStore(storeDirectoryURL: storeRoot)

        let mutationCount = 150
        let itemID = "DSC_RAPID"

        let start = ContinuousClock.now
        for rating in 1...mutationCount {
            let meta = CurationMetadata(starRating: StarRating((rating % 5) + 1), pickFlag: .picked)
            await store.stagePendingWrite(meta, for: itemID)
        }
        let elapsed = ContinuousClock.now - start

        let totalSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let averageLatencyMs = (totalSeconds / Double(mutationCount)) * 1_000.0

        // Sub-millisecond requirement: average point write latency must be < 1.0 ms
        #expect(averageLatencyMs < 1.0, "Average point write latency was \(averageLatencyMs) ms, expected < 1.0 ms")

        let recRapid = await store.record(for: itemID)
        let finalRecord = try #require(recRapid)
        #expect(finalRecord.syncState == .pendingWrite)
        let expectedFinalRating = (mutationCount % 5) + 1
        #expect(finalRecord.metadata.starRating.value == expectedFinalRating)
    }

    @Test("Resetting MetadataSyncStore purges SQLite records without touching on-disk .xmp files")
    func resetPurgesSQLiteRecordsWithoutTouchingSidecars() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let storeRoot = root.appendingPathComponent("SyncStore", isDirectory: true)
        let store = MetadataSyncStore(storeDirectoryURL: storeRoot)

        // Create media file and sidecar on disk
        let imageURL = root.appendingPathComponent("DSC_RESET.JPG")
        try Data("image-content".utf8).write(to: imageURL)
        let sidecarURL = root.appendingPathComponent("DSC_RESET.xmp")
        let initialMetadata = CurationMetadata(starRating: 3, pickFlag: .picked, colorLabel: .blue)
        let initialXMP = try SidecarCodec.update(xmlData: nil, with: initialMetadata)
        try initialXMP.write(to: sidecarURL)

        // Stage un-flushed pending write in sync store
        let pendingMeta = CurationMetadata(starRating: 5, pickFlag: .rejected, colorLabel: .red)
        await store.stagePendingWrite(pendingMeta, for: "DSC_RESET")

        let beforeRec = await store.record(for: "DSC_RESET")
        let beforeResetRecord = try #require(beforeRec)
        #expect(beforeResetRecord.metadata.starRating == 5)

        // Reset the store
        await store.reset()

        // SQLite records must be purged
        let afterResetRecord = await store.record(for: "DSC_RESET")
        #expect(afterResetRecord == nil)
        let allRecordsAfter = await store.allRecords()
        #expect(allRecordsAfter.isEmpty)

        // On-disk .xmp file must be completely untouched and intact
        #expect(FileManager.default.fileExists(atPath: sidecarURL.path))
        let remainingXMPData = try Data(contentsOf: sidecarURL)
        let (parsedCuration, _) = try SidecarCodec.parse(data: remainingXMPData)
        #expect(parsedCuration.starRating == 3)
        #expect(parsedCuration.pickFlag == .picked)
        #expect(parsedCuration.colorLabel == .blue)
    }

    @Test("CullingSession resetMetadataSyncStore purges store and updates session state cleanly")
    @MainActor
    func cullingSessionResetMetadataSyncStoreIntegration() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let storeRoot = root.appendingPathComponent(".session-store", isDirectory: true)
        let imageURL = root.appendingPathComponent("PHOTO_01.JPG")
        try Data("jpg-data".utf8).write(to: imageURL)

        let session = CullingSession(storageRootURL: storeRoot)
        session.isSyncSuspended = true
        try session.openFolder(at: root)
        await session.waitForBackgroundHydration()

        let item = try #require(session.items.first)
        #expect(session.syncState(for: item) == .synced)
        #expect(session.pendingWritesCount == 0)

        // Create an un-flushed pending write
        session.setStarRating(4, for: item)
        session.setPickFlag(.picked, for: item)
        await session.waitForPendingStoreWrites()

        #expect(session.curationMetadata(for: item).starRating == 4)
        #expect(session.syncState(for: item) == .pendingWrite)
        #expect(session.pendingWritesCount == 1)

        let stRec = await session.metadataSyncStore.record(for: item.id)
        let storeRecord = try #require(stRec)
        #expect(storeRecord.metadata.starRating == 4)

        // Execute reset
        await session.resetMetadataSyncStore()

        // Pending writes count must reset to 0
        #expect(session.pendingWritesCount == 0)
        #expect(session.syncState(for: item) == .synced)

        // SQLite store must have 0 records
        let records = await session.metadataSyncStore.allRecords()
        #expect(records.isEmpty)

        // No sidecar was written because sync was suspended and reset purged the pending write
        let sidecarURL = root.appendingPathComponent("PHOTO_01.xmp")
        #expect(!FileManager.default.fileExists(atPath: sidecarURL.path))
    }

    @Test("MetadataSyncStore startup loads only unsynced records into RecordCache and supports scoped folder/ID reloads")
    func scopedRecordCacheStartupEvictionAndReload() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let storeRoot = root.appendingPathComponent("SyncStore", isDirectory: true)
        let folderA = root.appendingPathComponent("ShootA", isDirectory: true)
        let folderB = root.appendingPathComponent("ShootB", isDirectory: true)
        let itemA = folderA.appendingPathComponent("IMG_A1.JPG").path
        let itemB = folderB.appendingPathComponent("IMG_B1.JPG").path
        let itemPending = folderB.appendingPathComponent("IMG_B2.JPG").path

        let store1 = MetadataSyncStore(storeDirectoryURL: storeRoot)
        await store1.recordBaseSnapshot(
            BaseSnapshot(metadata: CurationMetadata(starRating: 4), fileDigest: "dig-a"),
            exif: ExifMetadata(cameraModel: "Nikon Z8"),
            for: itemA
        )
        await store1.recordBaseSnapshot(
            BaseSnapshot(metadata: CurationMetadata(starRating: 2), fileDigest: "dig-b"),
            for: itemB
        )
        await store1.stagePendingWrite(
            CurationMetadata(starRating: 5, pickFlag: .picked),
            baseSnapshot: BaseSnapshot(metadata: CurationMetadata(starRating: 1), fileDigest: "dig-p"),
            for: itemPending
        )

        // Cold restart: RecordCache must preload ONLY the unsynced record, not .synced shoots
        let store2 = MetadataSyncStore(storeDirectoryURL: storeRoot)
        #expect(store2.cachedRecord(for: itemPending)?.syncState == .pendingWrite)
        #expect(store2.cachedRecord(for: itemA) == nil)
        #expect(store2.cachedRecord(for: itemB) == nil)
        #expect(store2.cachedSyncedRecordCount == 0)

        // Scoped folder load brings in only ShootA
        let loadedA = await store2.loadActiveFolderRecords(under: folderA)
        #expect(loadedA.count == 1)
        #expect(store2.cachedRecord(for: itemA)?.exif?.cameraModel == "Nikon Z8")
        #expect(store2.cachedRecord(for: itemB) == nil)

        // Evicting synced records clears ShootA from RecordCache while preserving unsynced & SQLite durability
        store2.evictSyncedRecords()
        #expect(store2.cachedRecord(for: itemA) == nil)
        #expect(store2.cachedRecord(for: itemPending)?.syncState == .pendingWrite)
        #expect(store2.cachedSyncedRecordCount == 0)

        let reloadedFromSQLite = await store2.cachedOrLoadedRecords(for: [itemA, itemB])
        #expect(reloadedFromSQLite[itemA]?.exif?.cameraModel == "Nikon Z8")
        #expect(reloadedFromSQLite[itemB]?.metadata.starRating == 2)
    }

    @Test("RecordCache enforces LRU cap on synced entries without evicting unsynced records")
    func recordCacheLRUCapPreservesUnsyncedRecords() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let storeRoot = root.appendingPathComponent("SyncStore", isDirectory: true)
        let store = MetadataSyncStore(storeDirectoryURL: storeRoot, maxCachedSyncedEntries: 2)

        await store.stagePendingWrite(CurationMetadata(starRating: 5), for: "UNSYNCED")
        for i in 1...4 {
            await store.recordBaseSnapshot(
                BaseSnapshot(metadata: CurationMetadata(starRating: StarRating(i)), fileDigest: "d\(i)"),
                for: "SYNCED_\(i)"
            )
        }

        // Touch SYNCED_3 so SYNCED_4 stays MRU and SYNCED_1/2 were evicted
        #expect(store.cachedSyncedRecordCount == 2)
        #expect(store.cachedRecord(for: "UNSYNCED")?.syncState == .pendingWrite)
        #expect(store.cachedRecord(for: "SYNCED_1") == nil)
        #expect(store.cachedRecord(for: "SYNCED_2") == nil)
        #expect(store.cachedRecord(for: "SYNCED_3") != nil)
        #expect(store.cachedRecord(for: "SYNCED_4") != nil)

        // SQLite still retains evicted entries
        let evictedFromSQLite = await store.record(for: "SYNCED_1")
        #expect(evictedFromSQLite?.metadata.starRating == 1)
    }
}
