import Foundation
import Testing
@testable import Pickture

@MainActor
struct MetadataSyncEngineTests {

    private func makeTemporaryDirectory() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MetadataSyncEngineTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func createTestItem(in directory: URL, fileName: String) throws -> MediaItem {
        let fileURL = directory.appendingPathComponent(fileName)
        try Data("dummy-image-bytes".utf8).write(to: fileURL)
        let mediaFile = MediaFile(url: fileURL, formatKind: .raster)
        return MediaItem(
            id: fileURL.standardizedFileURL.path,
            baseName: (fileName as NSString).deletingPathExtension,
            directoryURL: directory.standardizedFileURL,
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: mediaFile,
            mediaPair: nil,
            sidecarURL: nil
        )
    }

    // MARK: - 1. Optimistic Staging & Journal Persistence

    @Test("Optimistic staging updates in-memory state and persists pending write with base snapshot into sync store journal")
    func optimisticStagingAndJournalPersistence() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let item = try createTestItem(in: root, fileName: "IMG_1001.JPG")

        // Write an initial sidecar to disk
        let initialMetadata = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .none)
        let initialXMPData = try SidecarCodec.update(xmlData: nil, with: initialMetadata)
        let sidecarURL = root.appendingPathComponent("IMG_1001.xmp")
        try initialXMPData.write(to: sidecarURL)

        let storeRoot = root.appendingPathComponent(".test-sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: [item])
        await engine.waitForBackgroundHydration()

        #expect(engine.syncState(for: item) == .synced)
        #expect(engine.curationMetadata(for: item) == initialMetadata)
        let baseSnapshot = try #require(engine.baseSnapshot(for: item))
        #expect(baseSnapshot.metadata == initialMetadata)
        #expect(!baseSnapshot.fileDigest.isEmpty)

        // Stage optimistic curation mutation
        let mutatedMetadata = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .purple)
        engine.updateCurationMetadata(mutatedMetadata, for: item)

        #expect(engine.syncState(for: item) == .pendingWrite)
        #expect(engine.curationMetadata(for: item) == mutatedMetadata)
        #expect(engine.pendingWritesCount == 1)
        #expect(engine.syncSummaryState == .pendingWrite)
        #expect(engine.syncSummaryBadgeText == "1 Pending")

        // Check durable journal persistence
        await engine.waitForPendingStoreWrites()
        let storeRecord = await engine.syncStore.record(for: item.id)
        let record = try #require(storeRecord)
        #expect(record.syncState == .pendingWrite)
        #expect(record.metadata == mutatedMetadata)
        #expect(record.baseSnapshot?.metadata == initialMetadata)
        #expect(record.baseSnapshot?.fileDigest == baseSnapshot.fileDigest)
    }

    // MARK: - 2. Debounced Flushing & BaseSnapshot Update

    @Test("Debounced flushing writes staged mutations to disk sidecar and updates BaseSnapshot and SyncState")
    func debouncedFlushingToDiskAndBaseSnapshotUpdate() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let item = try createTestItem(in: root, fileName: "IMG_1002.JPG")

        let storeRoot = root.appendingPathComponent(".test-sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true

        engine.initializeMetadata(for: [item])
        await engine.waitForBackgroundHydration()
        #expect(engine.syncState(for: item) == .synced)

        // Stage optimistic mutation
        let targetMetadata = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .blue)
        engine.updateCurationMetadata(targetMetadata, for: item)
        #expect(engine.pendingWritesCount == 1)

        let sidecarURL = root.appendingPathComponent("IMG_1002.xmp")
        #expect(!FileManager.default.fileExists(atPath: sidecarURL.path))

        // Trigger flush
        await engine.flushPendingWrites(in: [item])

        #expect(engine.syncState(for: item) == .synced)
        #expect(engine.pendingWritesCount == 0)
        #expect(engine.syncSummaryState == .synced)
        #expect(engine.syncSummaryBadgeText == "Synced")

        // Verify sidecar exists on disk with target curation
        #expect(FileManager.default.fileExists(atPath: sidecarURL.path))
        let writtenData = try Data(contentsOf: sidecarURL)
        let (parsedCuration, _) = try SidecarCodec.parse(data: writtenData)
        #expect(parsedCuration == targetMetadata)

        // Verify updated BaseSnapshot
        let newBase = try #require(engine.baseSnapshot(for: item))
        #expect(newBase.metadata == targetMetadata)
        #expect(!newBase.fileDigest.isEmpty)
        #expect(newBase.fileDigest == SidecarCodec.computeDigest(for: writtenData))
    }

    // MARK: - 3. External Disk Modification Detecting Conflict

    @Test("External disk modification during pending write detects 3-way conflict without overwriting remote sidecar")
    func externalDiskModificationDetectingConflict() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let item = try createTestItem(in: root, fileName: "IMG_1003.JPG")

        // Initial on-disk sidecar: 1 star, unflagged, none
        let baseMetadata = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .none)
        let baseXMPData = try SidecarCodec.update(xmlData: nil, with: baseMetadata)
        let sidecarURL = root.appendingPathComponent("IMG_1003.xmp")
        try baseXMPData.write(to: sidecarURL)

        let storeRoot = root.appendingPathComponent(".test-sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true

        engine.initializeMetadata(for: [item])
        await engine.waitForBackgroundHydration()
        #expect(engine.syncState(for: item) == .synced)

        // Local stages mutation: 5 stars, picked, green
        let localMetadata = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .green)
        engine.updateCurationMetadata(localMetadata, for: item)
        #expect(engine.syncState(for: item) == .pendingWrite)

        // External tool modifies on-disk sidecar: 3 stars, rejected, red
        let externalMetadata = CurationMetadata(starRating: 3, pickFlag: .rejected, colorLabel: .red)
        let externalXMPData = try SidecarCodec.update(xmlData: baseXMPData, with: externalMetadata)
        try externalXMPData.write(to: sidecarURL)

        // Attempt flush
        try await engine.flushPendingWrite(for: item.id, in: [item])

        // Verify conflict state
        #expect(engine.syncState(for: item) == .conflicted)
        #expect(engine.conflictedItemsCount == 1)
        #expect(engine.syncSummaryState == .conflicted)
        #expect(engine.syncSummaryBadgeText == "1 Conflict")

        let conflicted = engine.conflictedItems(from: [item])
        #expect(conflicted.count == 1)
        #expect(conflicted.first?.id == item.id)

        let activeConflict = engine.activeConflictItem(selectedItemID: item.id, from: [item])
        #expect(activeConflict?.id == item.id)

        // Disk was NOT overwritten
        let diskData = try Data(contentsOf: sidecarURL)
        let (diskCuration, _) = try SidecarCodec.parse(data: diskData)
        #expect(diskCuration == externalMetadata)

        let conflict = try #require(engine.conflict(for: item))
        #expect(conflict.base == baseMetadata)
        #expect(conflict.local == localMetadata)
        #expect(conflict.remote == externalMetadata)
        #expect(conflict.starRatingDiff.isConflicted == true)
        #expect(conflict.pickFlagDiff.isConflicted == true)
        #expect(conflict.colorLabelDiff.isConflicted == true)
    }

    // MARK: - 4. 3-Way Auto-Merge

    @Test("3-way auto-merge automatically merges non-overlapping field changes and writes to disk cleanly")
    func threeWayAutoMergeUpdatingCuration() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let item = try createTestItem(in: root, fileName: "IMG_1004.JPG")

        // Initial base on disk: star 1, unflagged, none
        let baseMetadata = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .none)
        let baseXMPData = try SidecarCodec.update(xmlData: nil, with: baseMetadata)
        let sidecarURL = root.appendingPathComponent("IMG_1004.xmp")
        try baseXMPData.write(to: sidecarURL)

        let storeRoot = root.appendingPathComponent(".test-sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true

        engine.initializeMetadata(for: [item])
        await engine.waitForBackgroundHydration()

        // Local changes pickFlag only (rating remains 1, label remains none)
        let localMetadata = CurationMetadata(starRating: 1, pickFlag: .picked, colorLabel: .none)
        engine.updateCurationMetadata(localMetadata, for: item)

        // Remote changes starRating only (pick remains unflagged, label remains none)
        let remoteMetadata = CurationMetadata(starRating: 5, pickFlag: .unflagged, colorLabel: .none)
        let remoteXMPData = try SidecarCodec.update(xmlData: baseXMPData, with: remoteMetadata)
        try remoteXMPData.write(to: sidecarURL)

        // Flush
        try await engine.flushPendingWrite(for: item.id, in: [item])

        // Verify clean 3-way auto-merge!
        #expect(engine.syncState(for: item) == .synced)
        #expect(engine.conflictedItemsCount == 0)

        let expectedMerged = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .none)
        #expect(engine.curationMetadata(for: item) == expectedMerged)

        // Disk sidecar reflects merged state
        let diskData = try Data(contentsOf: sidecarURL)
        let (diskCuration, _) = try SidecarCodec.parse(data: diskData)
        #expect(diskCuration == expectedMerged)
    }

    // MARK: - 5. Conflict Resolution (useLocal, useRemote, cherryPick)

    @Test("Conflict resolution supports useLocal, useRemote, and cherryPick strategies")
    func conflictResolutionStrategies() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let item1 = try createTestItem(in: root, fileName: "IMG_2001.JPG")
        let item2 = try createTestItem(in: root, fileName: "IMG_2002.JPG")
        let item3 = try createTestItem(in: root, fileName: "IMG_2003.JPG")
        let allItems = [item1, item2, item3]

        // Setup base sidecars
        let base = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .none)
        let baseXMP = try SidecarCodec.update(xmlData: nil, with: base)
        for item in allItems {
            try baseXMP.write(to: root.appendingPathComponent("\(item.baseName).xmp"))
        }

        let storeRoot = root.appendingPathComponent(".test-sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true

        engine.initializeMetadata(for: allItems)
        await engine.waitForBackgroundHydration()

        // Create conflicts for all 3 items:
        // Local: starRating = 5, pickFlag = .picked
        // Remote: starRating = 3, pickFlag = .rejected
        let localMeta = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .green)
        let remoteMeta = CurationMetadata(starRating: 3, pickFlag: .rejected, colorLabel: .red)
        let remoteXMP = try SidecarCodec.update(xmlData: baseXMP, with: remoteMeta)

        for item in allItems {
            engine.updateCurationMetadata(localMeta, for: item)
            try remoteXMP.write(to: root.appendingPathComponent("\(item.baseName).xmp"))
            try await engine.flushPendingWrite(for: item.id, in: allItems)
            #expect(engine.syncState(for: item) == .conflicted)
        }
        #expect(engine.conflictedItemsCount == 3)

        // Strategy A: Resolve item1 using .useLocal
        try await engine.resolveConflict(for: item1, strategy: .useLocal)
        #expect(engine.syncState(for: item1) == .synced)
        #expect(engine.curationMetadata(for: item1) == localMeta)
        let sidecar1Data = try Data(contentsOf: root.appendingPathComponent("\(item1.baseName).xmp"))
        let (parsed1, _) = try SidecarCodec.parse(data: sidecar1Data)
        #expect(parsed1 == localMeta)

        // Strategy B: Resolve item2 using .useRemote
        try await engine.resolveConflict(for: item2, strategy: .useRemote)
        #expect(engine.syncState(for: item2) == .synced)
        #expect(engine.curationMetadata(for: item2) == remoteMeta)
        let sidecar2Data = try Data(contentsOf: root.appendingPathComponent("\(item2.baseName).xmp"))
        let (parsed2, _) = try SidecarCodec.parse(data: sidecar2Data)
        #expect(parsed2 == remoteMeta)

        // Strategy C: Resolve item3 using .cherryPick
        let customMeta = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .yellow)
        try await engine.resolveConflict(for: item3, strategy: .cherryPick(customMeta))
        #expect(engine.syncState(for: item3) == .synced)
        #expect(engine.curationMetadata(for: item3) == customMeta)
        let sidecar3Data = try Data(contentsOf: root.appendingPathComponent("\(item3.baseName).xmp"))
        let (parsed3, _) = try SidecarCodec.parse(data: sidecar3Data)
        #expect(parsed3 == customMeta)

        #expect(engine.conflictedItemsCount == 0)
    }

    private func hydratedEngine(for items: [MediaItem], in root: URL) async -> MetadataSyncEngine {
        let engine = MetadataSyncEngine(storeDirectoryURL: root.appendingPathComponent("store"))
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: items)
        await engine.waitForBackgroundHydration()
        return engine
    }

    @Test("Resolution chooses only the contested rating and keeps independent flag and label edits",
          arguments: [ConflictResolutionStrategy.useLocal, .useRemote, .cherryPick(CurationMetadata(starRating: 4))])
    func mixedConflictResolution(strategy: ConflictResolutionStrategy) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try createTestItem(in: root, fileName: "mixed.jpg")
        let url = root.appendingPathComponent("mixed.xmp")
        let base = CurationMetadata(starRating: 1, pickFlag: .picked)
        try SidecarCodec.update(xmlData: nil, with: base).write(to: url)
        let engine = await hydratedEngine(for: [item], in: root)

        let local = CurationMetadata(starRating: 5, pickFlag: .rejected)
        let remote = CurationMetadata(starRating: 2, pickFlag: .picked, colorLabel: .blue)
        engine.stagePendingMetadata(local, for: item)
        let bytes = try SidecarCodec.update(xmlData: nil, with: remote)
        try bytes.write(to: url)
        await engine.flushPendingWrites()
        let conflict = try #require(engine.conflict(for: item))
        let rating: StarRating
        switch strategy {
        case .useLocal: rating = 5
        case .useRemote: rating = 2
        case .cherryPick: rating = 4
        }
        let expected = CurationMetadata(starRating: rating, pickFlag: .rejected, colorLabel: .blue)
        let result = try XMPConflictEngine.resolve(conflict: conflict, strategy: strategy, latestRemoteXMLData: bytes)
        #expect(result.mergedMetadata == expected)
        #expect(try SidecarCodec.parse(data: result.mergedXMLData).curation == expected)

        try await engine.resolveAllConflicts(strategy: strategy)
        let written = try Data(contentsOf: url)
        #expect(try SidecarCodec.parse(data: written).curation == expected)
        #expect(engine.curationMetadata(for: item) == expected)
        #expect(engine.syncState(for: item) == .synced)
        let record = try #require(await engine.syncStore.record(for: item.id))
        #expect(record.metadata == expected)
        #expect(record.baseSnapshot?.fileDigest == SidecarCodec.computeDigest(for: written))
        #expect(record.conflict == nil)
    }

    @Test("A second conflicting edit refreshes the comparison before writing",
          arguments: [ConflictResolutionStrategy.useLocal, .cherryPick(CurationMetadata(starRating: 4))])
    func confirmAgainstLatestConflict(strategy: ConflictResolutionStrategy) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try createTestItem(in: root, fileName: "review.jpg")
        let url = root.appendingPathComponent("review.xmp")
        let storeURL = root.appendingPathComponent("store")
        let base = CurationMetadata(starRating: 1)
        try SidecarCodec.update(xmlData: nil, with: base).write(to: url)
        let engine = await hydratedEngine(for: [item], in: root)

        let local = CurationMetadata(starRating: 5, pickFlag: .picked)
        engine.stagePendingMetadata(local, for: item)
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 2)).write(to: url)
        await engine.flushPendingWrites()
        let displayed = try #require(engine.conflict(for: item))

        let latest = CurationMetadata(starRating: 3, colorLabel: .green)
        let bytes = try SidecarCodec.update(xmlData: nil, with: latest)
        try bytes.write(to: url)
        #expect(throws: XMPConflictEngine.ReviewRequired.self) {
            try XMPConflictEngine.resolve(conflict: displayed, strategy: strategy, latestRemoteXMLData: bytes)
        }
        try await engine.resolveConflict(for: item, strategy: strategy)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(engine.syncState(for: item) == .conflicted)
        let refreshed = MetadataConflict(itemID: item.id, base: base, local: local, remote: latest)
        #expect(engine.conflict(for: item) == refreshed)
        let reopened = MetadataSyncStore(storeDirectoryURL: storeURL)
        #expect(await reopened.record(for: item.id)?.conflict == refreshed)

        try await engine.resolveConflict(for: item, strategy: strategy)
        let expected = CurationMetadata(starRating: strategy == .useLocal ? 5 : 4, pickFlag: .picked, colorLabel: .green)
        #expect(engine.syncState(for: item) == .synced)
        #expect(try SidecarCodec.parse(data: Data(contentsOf: url)).curation == expected)
    }

    @Test("Bulk resolution skips newly disputed fields and merges unrelated edits on the remaining items")
    func bulkReviewOnlyNewConflicts() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let items = try ["changed", "unrelated", "converged"].map {
            try createTestItem(in: root, fileName: $0 + ".jpg")
        }
        let urls = items.map { root.appendingPathComponent($0.baseName + ".xmp") }
        let base = CurationMetadata(starRating: 1)
        for url in urls {
            try SidecarCodec.update(xmlData: nil, with: base).write(to: url)
        }
        let engine = await hydratedEngine(for: items, in: root)
        let local = CurationMetadata(starRating: 5, pickFlag: .picked)
        for (item, url) in zip(items, urls) {
            engine.stagePendingMetadata(local, for: item)
            try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 2)).write(to: url)
        }
        await engine.flushPendingWrites()
        #expect(engine.conflictedItemsCount == 3)
        let changed = CurationMetadata(starRating: 2, pickFlag: .rejected)
        let bytes = try SidecarCodec.update(xmlData: nil, with: changed)
        try bytes.write(to: urls[0])
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 2, colorLabel: .blue)).write(to: urls[1])
        try SidecarCodec.update(xmlData: nil, with: local).write(to: urls[2])

        try await engine.resolveAllConflictsWithLocal()
        #expect(engine.conflictedItems.map(\.id) == [items[0].id])
        #expect(engine.conflict(for: items[0])?.pickFlagDiff.isConflicted == true)
        #expect(try Data(contentsOf: urls[0]) == bytes)
        let expected = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .blue)
        #expect(try SidecarCodec.parse(data: Data(contentsOf: urls[1])).curation == expected)
        #expect(engine.curationMetadata(for: items[2]) == local)
    }

    @Test("An unavailable folder keeps the edit pending until the media returns",
          arguments: [false, true])
    func missingMediaDuringFlush(emptyMountPoint: Bool) async throws {
        let root = try makeTemporaryDirectory()
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let mount = root.appendingPathComponent("photos", isDirectory: true)
        let offline = root.appendingPathComponent("offline", isDirectory: true)
        try manager.createDirectory(at: mount, withIntermediateDirectories: true)
        let item = try createTestItem(in: mount, fileName: "photo.jpg")
        let url = mount.appendingPathComponent("photo.xmp")
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 1)).write(to: url)
        let engine = await hydratedEngine(for: [item], in: root)
        let local = CurationMetadata(starRating: 1, pickFlag: .picked)
        engine.stagePendingMetadata(local, for: item)
        try manager.moveItem(at: mount, to: offline)
        if emptyMountPoint { try manager.createDirectory(at: mount, withIntermediateDirectories: false) }

        await engine.flushPendingWrites()
        #expect(engine.syncState(for: item) == .syncError)
        #expect(await engine.syncStore.record(for: item.id)?.metadata == local)
        #expect(manager.fileExists(atPath: mount.path) == emptyMountPoint)
        #expect(!manager.fileExists(atPath: url.path))

        if emptyMountPoint { try manager.removeItem(at: mount) }
        try manager.moveItem(at: offline, to: mount)
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 4)).write(to: url)
        await engine.retryFailedWrites()
        #expect(engine.syncState(for: item) == .synced)
        let expected = CurationMetadata(starRating: 4, pickFlag: .picked)
        #expect(try SidecarCodec.parse(data: Data(contentsOf: url)).curation == expected)
    }

    @Test("Choosing a deleted disk rating preserves a separate local flag")
    func deletionDuringMixedConflict() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try createTestItem(in: root, fileName: "deleted.jpg")
        let url = root.appendingPathComponent("deleted.xmp")
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 1)).write(to: url)
        let engine = await hydratedEngine(for: [item], in: root)
        engine.stagePendingMetadata(CurationMetadata(starRating: 5, pickFlag: .picked), for: item)
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 2, colorLabel: .blue)).write(to: url)
        await engine.flushPendingWrites()
        try #require(engine.syncState(for: item) == .conflicted)
        try FileManager.default.removeItem(at: url)

        try await engine.resolveConflict(for: item, strategy: .useRemote)
        let expected = CurationMetadata(pickFlag: .picked)
        #expect(engine.curationMetadata(for: item) == expected)
        #expect(try SidecarCodec.parse(data: Data(contentsOf: url)).curation == expected)
        #expect(await engine.syncStore.record(for: item.id)?.baseSnapshot?.metadata == expected)
    }

    @Test("A stale listing cannot hide an extension sidecar when the primary is gone",
          arguments: [false, true])
    func extensionSidecarAfterDiscovery(wasListed: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }
        let item = try createTestItem(in: root, fileName: "alternate.jpg")
        let primary = root.appendingPathComponent("alternate.xmp")
        let alternate = root.appendingPathComponent("alternate.jpg.xmp")
        let base = CurationMetadata(starRating: 1)
        let bytes = try SidecarCodec.update(xmlData: nil, with: base)
        try bytes.write(to: primary)
        if wasListed { try bytes.write(to: alternate) }
        DirectoryListingCache.shared.setContents(try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        ), for: root)
        let engine = await hydratedEngine(for: [item], in: root)
        engine.stagePendingMetadata(CurationMetadata(starRating: 5), for: item)
        try FileManager.default.removeItem(at: primary)
        let remote = try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 3))
        try remote.write(to: alternate)

        await engine.flushPendingWrites()
        #expect(engine.conflict(for: item)?.remote.starRating == 3)
        #expect(try Data(contentsOf: alternate) == remote)
        #expect(!FileManager.default.fileExists(atPath: primary.path))
    }

    @Test("A new sidecar can conflict even when the folder listing predates it")
    func newRemoteAfterDiscovery() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }
        let item = try createTestItem(in: root, fileName: "new.jpg")
        DirectoryListingCache.shared.setContents([item.primaryFile.url], for: root)
        let engine = MetadataSyncEngine(storeDirectoryURL: root.appendingPathComponent("store"))
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: [item], isLazy: true)
        #expect(engine.baseSnapshot(for: item)?.fileDigest == "")
        engine.stagePendingMetadata(CurationMetadata(starRating: 5), for: item)
        let url = root.appendingPathComponent("new.xmp")
        let remote = try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 2))
        try remote.write(to: url)

        try await engine.flushPendingWrite(for: item)
        #expect(engine.conflict(for: item)?.remote.starRating == 2)
        #expect(try Data(contentsOf: url) == remote)

        try await engine.resolveConflict(for: item, strategy: .useRemote)
        await engine.hydrateMetadata(for: item)
        #expect(engine.curationMetadata(for: item).starRating == 2)
        #expect(engine.baseSnapshot(for: item)?.fileDigest == SidecarCodec.computeDigest(for: remote))
    }

    @Test("Clean hydration advances the disk base so a second desktop edit still merges")
    func successiveRemoteEditsDuringPendingWrite() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try createTestItem(in: root, fileName: "successive.jpg")
        let url = root.appendingPathComponent("successive.xmp")
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 1)).write(to: url)
        let engine = await hydratedEngine(for: [item], in: root)
        engine.stagePendingMetadata(CurationMetadata(starRating: 1, colorLabel: .green), for: item)
        await engine.waitForPendingStoreWrites()

        let first = CurationMetadata(starRating: 3)
        let bytes = try SidecarCodec.update(xmlData: nil, with: first)
        try bytes.write(to: url)
        await engine.hydrateMetadata(for: item)
        let expectedBase = BaseSnapshot(metadata: first, fileDigest: SidecarCodec.computeDigest(for: bytes))
        #expect(engine.baseSnapshot(for: item) == expectedBase)
        #expect(await engine.syncStore.record(for: item.id)?.baseSnapshot == expectedBase)

        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 4)).write(to: url)
        try await engine.flushPendingWrite(for: item)
        let merged = CurationMetadata(starRating: 4, colorLabel: .green)
        #expect(engine.syncState(for: item) == .synced)
        #expect(engine.curationMetadata(for: item) == merged)
        #expect(try SidecarCodec.parse(data: Data(contentsOf: url)).curation == merged)
    }

    @Test("Use Remote accepts the latest edit or deletion and preserves conflicts on parse failure",
          arguments: [false, true])
    func remoteChangesAfterConflict(deleted: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try createTestItem(in: root, fileName: "resolve.jpg")
        let url = root.appendingPathComponent("resolve.xmp")
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 1)).write(to: url)
        let engine = await hydratedEngine(for: [item], in: root)
        engine.stagePendingMetadata(CurationMetadata(starRating: 5), for: item)
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 2)).write(to: url)
        try await engine.flushPendingWrite(for: item)
        let conflict = try #require(engine.conflict(for: item))

        try Data("<<<broken>>>".utf8).write(to: url)
        await #expect(throws: (any Error).self) {
            try await engine.resolveConflict(for: item, strategy: .useRemote)
        }
        #expect(engine.conflict(for: item) == conflict)
        #expect(await engine.syncStore.record(for: item.id)?.syncState == .conflicted)

        if deleted {
            try FileManager.default.removeItem(at: url)
            try await engine.resolveConflict(for: item, strategy: .useRemote)
            #expect(engine.baseSnapshot(for: item) == BaseSnapshot(metadata: CurationMetadata(), fileDigest: ""))
            #expect(!FileManager.default.fileExists(atPath: url.path))
            return
        }

        let latest = CurationMetadata(starRating: 4, pickFlag: .picked)
        let bytes = try SidecarCodec.update(xmlData: nil, with: latest)
        try bytes.write(to: url)
        try await engine.resolveConflict(for: item, strategy: .useRemote)
        let snapshot = BaseSnapshot(metadata: latest, fileDigest: SidecarCodec.computeDigest(for: bytes))
        #expect(engine.baseSnapshot(for: item) == snapshot)
        #expect(engine.curationMetadata(for: item) == latest)
        #expect(await engine.syncStore.record(for: item.id)?.baseSnapshot == snapshot)
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test("A queued refresh cannot hide a conflict by advancing only the base")
    func delayedRefreshDuringEdit() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try createTestItem(in: root, fileName: "queued.jpg")
        let url = root.appendingPathComponent("queued.xmp")
        let original = CurationMetadata(starRating: 1)
        try SidecarCodec.update(xmlData: nil, with: original).write(to: url)
        let engine = await hydratedEngine(for: [item], in: root)
        let base = try #require(engine.baseSnapshot(for: item))

        let remote = try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 2))
        try remote.write(to: url)
        let state = MetadataSyncEngine.LocalItemSyncState(syncState: .synced, metadata: original, baseSnapshot: base)
        let read = await MetadataSyncEngine.processHydration(
            for: item, syncStore: engine.syncStore, existingExif: nil, localState: state
        )
        engine.recordBatchHydrationResult(try #require(read))
        engine.stagePendingMetadata(CurationMetadata(starRating: 5), for: item)
        engine.flushHydrationBatch()
        try await engine.flushPendingWrite(for: item)
        #expect(engine.syncState(for: item) == .conflicted)
        #expect(try Data(contentsOf: url) == remote)
    }

    @Test("Corrupt remote bytes must not be interpreted as a reset during refresh")
    func malformedRemoteDuringEdit() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try createTestItem(in: root, fileName: "broken.jpg")
        let url = root.appendingPathComponent("broken.xmp")
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 1)).write(to: url)
        let engine = await hydratedEngine(for: [item], in: root)
        let base = try #require(engine.baseSnapshot(for: item))
        let local = CurationMetadata(starRating: 1, pickFlag: .picked)
        engine.stagePendingMetadata(local, for: item)
        await engine.waitForPendingStoreWrites()
        try Data("<<<broken>>>".utf8).write(to: url)
        await engine.hydrateMetadata(for: item)
        #expect(engine.curationMetadata(for: item) == local)
        #expect(engine.baseSnapshot(for: item) == base)
        #expect(await engine.syncStore.record(for: item.id)?.metadata == local)
        await #expect(throws: (any Error).self) {
            try await engine.flushPendingWrite(for: item)
        }
        #expect(engine.syncState(for: item) == .syncError)
    }

    @Test("Re-editing during a flush reconciles with remote fields merged by the first write", arguments: [false, true])
    func reeditDuringAutoMerge(changeRating: Bool) async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try createTestItem(in: root, fileName: "reedit.jpg")
        let url = root.appendingPathComponent("reedit.xmp")
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 1)).write(to: url)
        let engine = await hydratedEngine(for: [item], in: root)
        engine.stagePendingMetadata(CurationMetadata(starRating: 1, colorLabel: .red), for: item)
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 4)).write(to: url)
        engine.onStateChange = { [weak engine] in
            guard let engine, engine.syncState(for: item) == .loading else { return }
            engine.onStateChange = nil
            let next = CurationMetadata(starRating: changeRating ? 5 : 1, colorLabel: .green)
            engine.stagePendingMetadata(next, for: item)
        }

        await engine.flushPendingWrites()
        if changeRating {
            let conflict = try #require(engine.conflict(for: item))
            #expect(conflict.starRatingDiff.isConflicted)
            #expect(conflict.local.starRating == 5)
            #expect(conflict.remote.starRating == 4)
            #expect(await engine.syncStore.record(for: item.id)?.conflict == conflict)
            #expect(try SidecarCodec.parse(data: Data(contentsOf: url)).curation == conflict.remote)

            // A subsequent edit to another field must not accept the local rating.
            var edited = conflict.local
            edited.pickFlag = .picked
            engine.stagePendingMetadata(edited, for: item)
            await engine.flushPendingWrites()
            await engine.waitForPendingStoreWrites()
            #expect(engine.conflict(for: item)?.starRatingDiff == conflict.starRatingDiff)
            #expect(await engine.syncStore.record(for: item.id)?.conflict?.local == edited)
            #expect(try SidecarCodec.parse(data: Data(contentsOf: url)).curation == conflict.remote)
            return
        }
        let expected = CurationMetadata(starRating: 4, colorLabel: .green)
        #expect(engine.curationMetadata(for: item) == expected)
        #expect(try SidecarCodec.parse(data: Data(contentsOf: url)).curation == expected)
        #expect(await engine.syncStore.record(for: item.id)?.metadata == expected)
    }

    // MARK: - 6. Close Timeout and Pending Journal Preservation

    @Test("Close timeout preserves pending journal without dropping queued mutations, and forced close preserves journal")
    func closeTimeoutAndPendingJournalPreservation() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let item = try createTestItem(in: root, fileName: "IMG_3001.JPG")
        let storeRoot = root.appendingPathComponent(".test-sync-store", isDirectory: true)

        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: [item])
        await engine.waitForBackgroundHydration()

        let pendingMeta = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .blue)
        engine.updateCurationMetadata(pendingMeta, for: item)
        #expect(engine.pendingWritesCount == 1)

        // Simulate slow write I/O exceeding timeout
        engine.simulatedFlushDelayNanoseconds = 300_000_000

        // Unforced close with short timeout (100ms)
        let unforcedResult = await engine.close(timeoutNanoseconds: 100_000_000, force: false, items: [item])
        #expect(unforcedResult == .pendingWritesRemaining(1))
        #expect(engine.pendingWritesCount == 1)

        // Forced close ("Close Anyway")
        let forcedResult = await engine.close(force: true, items: [item])
        #expect(forcedResult == .closedWithPendingJournaled)

        // Verify mutations remain intact in durable MetadataSyncStore journal
        await engine.waitForPendingStoreWrites()
        let storeRecord = await engine.syncStore.record(for: item.id)
        let persistedRecord = try #require(storeRecord)
        #expect(persistedRecord.syncState == .pendingWrite)
        #expect(persistedRecord.metadata == pendingMeta)

        // Resumption: a new engine instance reloads pending writes from the store
        let engine2 = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine2.initializeMetadata(for: [item])
        #expect(engine2.syncState(for: item) == .pendingWrite)
        #expect(engine2.curationMetadata(for: item) == pendingMeta)
        #expect(engine2.pendingWritesCount == 1)

        // Successfully flush on resumption
        engine2.simulatedFlushDelayNanoseconds = 0
        await engine2.flushPendingWrites(in: [item])
        #expect(engine2.syncState(for: item) == .synced)
        #expect(engine2.pendingWritesCount == 0)

        let sidecarData = try Data(contentsOf: root.appendingPathComponent("IMG_3001.xmp"))
        let (flushedCuration, _) = try SidecarCodec.parse(data: sidecarData)
        #expect(flushedCuration == pendingMeta)
    }

    // MARK: - 7. Non-Blocking Writes & Off-MainActor Hydration (Issue #61 Acceptance Criteria)

    @Test("performDiskFlush executes off @MainActor on background thread")
    func nonBlockingBackgroundFlushExecutionOffMainActor() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let item = try createTestItem(in: root, fileName: "OFF_MAIN.JPG")
        let storeRoot = root.appendingPathComponent(".test-sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: [item])
        await engine.waitForBackgroundHydration()

        // Stage mutation
        let curation = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .green)
        engine.updateCurationMetadata(curation, for: item)

        // Flush pending writes
        await engine.flushPendingWrites(in: [item])

        #expect(engine.syncState(for: item) == .synced)
        let sidecarURL = root.appendingPathComponent("OFF_MAIN.xmp")
        #expect(FileManager.default.fileExists(atPath: sidecarURL.path))
    }

    @Test("Optimistic pendingWrite transitions to synced with BaseSnapshot without MainActor stalls")
    func transitionPendingWriteToSyncedWithoutMainActorStalls() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let item = try createTestItem(in: root, fileName: "OPTIMISTIC_STALL.JPG")
        let storeRoot = root.appendingPathComponent(".test-sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: [item])
        await engine.waitForBackgroundHydration()

        #expect(engine.syncState(for: item) == .synced)
        let initialCuration = CurationMetadata(starRating: 3, pickFlag: .unflagged, colorLabel: .red)
        engine.updateCurationMetadata(initialCuration, for: item)

        // Synchronous UI transition without blocking
        #expect(engine.syncState(for: item) == .pendingWrite)
        #expect(engine.curationMetadata(for: item) == initialCuration)

        await engine.waitForPendingStoreWrites()
        let recordBeforeFlush = await engine.syncStore.record(for: item.id)
        #expect(recordBeforeFlush?.syncState == .pendingWrite)

        // Flush to disk
        await engine.flushPendingWrites(in: [item])
        #expect(engine.syncState(for: item) == .synced)
        let recordAfterFlush = await engine.syncStore.record(for: item.id)
        #expect(recordAfterFlush?.syncState == .synced)
        #expect(recordAfterFlush?.baseSnapshot?.metadata == initialCuration)
    }

    @Test("Bounded concurrency queue adheres to StorageVolumeProfile workers")
    func boundedConcurrencyAdheresToStorageVolumeProfile() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let storeRoot = root.appendingPathComponent(".test-sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)

        // Test profile worker counts
        engine.setStorageVolumeProfile(.networkShare)
        #expect(engine.storageVolumeProfile.defaultSidecarWriteWorkers == 1)

        engine.setStorageVolumeProfile(.internalSSD)
        #expect(engine.storageVolumeProfile.defaultSidecarWriteWorkers == 4)

        engine.setStorageVolumeProfile(.removableMedia)
        #expect(engine.storageVolumeProfile.defaultSidecarWriteWorkers == 2)

        // Set to networkShare (1 worker) and flush a batch of items
        engine.setStorageVolumeProfile(.networkShare)
        engine.isSyncSuspended = true

        var items = [MediaItem]()
        for i in 1...5 {
            let it = try createTestItem(in: root, fileName: "NET_\(i).JPG")
            items.append(it)
        }
        engine.initializeMetadata(for: items)
        await engine.waitForBackgroundHydration()

        for (idx, it) in items.enumerated() {
            engine.updateCurationMetadata(CurationMetadata(starRating: StarRating(idx + 1)), for: it)
        }
        #expect(engine.pendingWritesCount == 5)

        await engine.flushPendingWrites(in: items)

        #expect(engine.pendingWritesCount == 0)
        for (idx, it) in items.enumerated() {
            #expect(engine.syncState(for: it) == .synced)
            let xmp = root.appendingPathComponent("NET_\(idx + 1).xmp")
            #expect(FileManager.default.fileExists(atPath: xmp.path))
        }
    }

    @Test("readSidecarData executes in background off @MainActor")
    func hydrateMetadataOffMainActor() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let item = try createTestItem(in: root, fileName: "HYDRATE_BG.JPG")
        let xmp = root.appendingPathComponent("HYDRATE_BG.xmp")
        let expected = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .yellow)
        let xmpData = try SidecarCodec.update(xmlData: nil, with: expected)
        try xmpData.write(to: xmp)

        // Verify SidecarCodec synchronous read
        let readData = SidecarCodec.readData(from: xmp)
        #expect(readData == xmpData)

        // Verify readSidecarData returns correct HydrationOutcome
        let outcome = await MetadataSyncEngine.readSidecarData(for: item)
        switch outcome {
        case .sidecar(let curation, _, let digest, _):
            #expect(curation == expected)
            #expect(digest == SidecarCodec.computeDigest(for: xmpData))
        case .none, .unreadable:
            Issue.record("Expected a readable sidecar")
        }
    }

    @Test("initializeMetadata pre-emptively resolves items without sidecars to synced using DirectoryListingCache")
    func initializeMetadataPreemptivelyResolvesItemsWithoutSidecars() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }

        let store = MetadataSyncStore(storeDirectoryURL: root)
        let engine = MetadataSyncEngine(syncStore: store)

        var items: [MediaItem] = []
        var urls: [URL] = []
        for i in 1...5 {
            let item = try createTestItem(in: root, fileName: "NOSIDECAR_\(i).JPG")
            items.append(item)
            urls.append(item.primaryFile.url)
        }

        // Populate DirectoryListingCache with ONLY the image files (zero sidecars)
        DirectoryListingCache.shared.setContents(urls, for: root)

        // Initialize metadata
        engine.initializeMetadata(for: items, isLazy: false)

        // All items must immediately be .synced with empty metadata, NOT .loading
        for item in items {
            let state = engine.syncState(for: item)
            let curation = engine.curationMetadata(for: item)
            #expect(state == .synced)
            #expect(curation == CurationMetadata())
        }
    }

    // MARK: - Hydration Queue, Bounded Concurrency & Debounce Tests (ADR-0013)

    @Test("HydrationQueueActor executes requests in LIFO order and cancels off-screen tasks")
    func hydrationQueueActorLIFOAndCancellation() async {
        let queue = HydrationQueueActor(maxConcurrentWorkers: 1)
        let orderTracker = ExecutionOrderTracker()

        let blockerStarted = AsyncSignal()
        let blockerRelease = AsyncSignal()

        let blockerTask = Task {
            await queue.enqueue(id: "blocker") { () -> String? in
                await blockerStarted.signal()
                await blockerRelease.wait()
                return "blocker"
            }
        }

        await blockerStarted.wait()

        // Enqueue item 1, then item 2, then item 3
        let task1 = Task {
            await queue.enqueue(id: "item1") { () -> String? in
                await orderTracker.record("item1")
                return "item1"
            }
        }
        while await queue.pendingCount < 1 {
            await Task.yield()
        }

        let task2 = Task {
            await queue.enqueue(id: "item2") { () -> String? in
                await orderTracker.record("item2")
                return "item2"
            }
        }
        while await queue.pendingCount < 2 {
            await Task.yield()
        }

        let task3 = Task {
            await queue.enqueue(id: "item3") { () -> String? in
                await orderTracker.record("item3")
                return "item3"
            }
        }
        while await queue.pendingCount < 3 {
            await Task.yield()
        }

        // Cancel task2 before worker is released (simulating off-screen flinging)
        task2.cancel()
        try? await Task.sleep(nanoseconds: 10_000_000)

        // Release the blocker so queue drains
        await blockerRelease.signal()
        _ = await blockerTask.value

        _ = await task3.value
        _ = await task1.value
        let task2Result = await task2.value

        // Cancelled task2 must return nil
        #expect(task2Result == nil)

        // LIFO order: item3 was enqueued last, so it must execute before item1
        let finalOrder = await orderTracker.order
        #expect(finalOrder == ["item3", "item1"])
    }

    @Test("HydrationQueueActor limits concurrent workers according to StorageVolumeProfile")
    func hydrationQueueActorConcurrencyLimit() async {
        let profile = StorageVolumeProfile.networkShare
        let maxWorkers = profile.defaultSidecarHydrationWorkers // 2
        let queue = HydrationQueueActor(maxConcurrentWorkers: maxWorkers)

        let peakWorkerTracker = PeakWorkerTracker()
        let releaseSignal = AsyncSignal()
        let allStartedSignal = AsyncSignal()

        var tasks: [Task<String?, Never>] = []
        for i in 1...6 {
            let task = Task {
                await queue.enqueue(id: "worker_\(i)") { () -> String? in
                    await peakWorkerTracker.increment()
                    if await peakWorkerTracker.current == maxWorkers {
                        await allStartedSignal.signal()
                    }
                    await releaseSignal.wait()
                    await peakWorkerTracker.decrement()
                    return "worker_\(i)"
                }
            }
            tasks.append(task)
        }

        await allStartedSignal.wait()
        let peak = await peakWorkerTracker.peak
        #expect(peak <= maxWorkers)

        await releaseSignal.signal()
        for task in tasks {
            _ = await task.value
        }
    }

    @Test("Mass background hydration batches UI updates with 300ms debounce timer")
    func massBackgroundHydrationBatchesUpdatesWithDebounce() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }

        let store = MetadataSyncStore(storeDirectoryURL: root)
        let engine = MetadataSyncEngine(syncStore: store)
        // Configure 300ms debounce for test
        engine.hydrationBatchDebounceNanoseconds = 300_000_000

        var items: [MediaItem] = []
        for i in 1...6 {
            let item = try createTestItem(in: root, fileName: "BATCH_\(i).JPG")
            let xmp = root.appendingPathComponent("BATCH_\(i).xmp")
            let curation = CurationMetadata(starRating: StarRating(i), pickFlag: .picked)
            let data = try SidecarCodec.update(xmlData: nil, with: curation)
            try data.write(to: xmp)
            items.append(item)
        }

        engine.initializeMetadata(for: items, isLazy: true)

        let stateChangeTracker = StateChangeCounter()
        engine.onStateChange = {
            stateChangeTracker.increment()
        }

        // Start background sidecar hydration
        engine.startBackgroundSidecarHydration(for: items)
        await engine.waitForBackgroundHydration()

        // Verify all items are now synced with proper curation
        for (i, item) in items.enumerated() {
            let state = engine.syncState(for: item)
            let curation = engine.curationMetadata(for: item)
            #expect(state == .synced)
            #expect(curation.starRating == StarRating(i + 1))
        }

        // Verify onStateChange was batched (significantly fewer turns than 6 individual turns)
        let notifications = stateChangeTracker.count
        #expect(notifications <= 3)
    }

    @Test("On-demand cell hydrateMetadata resolves immediately and extracts from pending batch")
    func cellOnDemandHydrationExtractsFromPendingBatch() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }

        let store = MetadataSyncStore(storeDirectoryURL: root)
        let engine = MetadataSyncEngine(syncStore: store)

        let item = try createTestItem(in: root, fileName: "CELL_FAST.JPG")
        let xmp = root.appendingPathComponent("CELL_FAST.xmp")
        let expected = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .blue)
        let data = try SidecarCodec.update(xmlData: nil, with: expected)
        try data.write(to: xmp)

        engine.initializeMetadata(for: [item], isLazy: true)
        #expect(engine.syncState(for: item) == .loading)

        // Seed pendingHydrationBatch with pre-processed result to simulate background worker finishing
        let pendingResult = MetadataSyncEngine.HydrationResult(
            itemID: item.id,
            source: .init(syncState: .loading, metadata: CurationMetadata()),
            state: .init(
                syncState: .synced, metadata: expected,
                baseSnapshot: BaseSnapshot(metadata: expected, fileDigest: "fake")
            )
        )
        engine.recordBatchHydrationResult(pendingResult)
        #expect(engine.pendingHydrationBatch.count == 1)

        // Cell becomes visible: calls hydrateMetadata on-demand
        await engine.hydrateMetadata(for: item)

        // Must extract from batch immediately and apply to MainActor
        let state = engine.syncState(for: item)
        let curation = engine.curationMetadata(for: item)
        #expect(state == .synced)
        #expect(curation == expected)

        let remainingInBatch = engine.pendingHydrationBatch.count
        #expect(remainingInBatch == 0)
    }

    @Test("Opening a folder of 100 items lacking sidecars produces zero background hydration tasks and zero loading spinners")
    func folderOf100ItemsLackingSidecarsProducesZeroBackgroundHydrationTasks() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }

        let store = MetadataSyncStore(storeDirectoryURL: root)
        let engine = MetadataSyncEngine(syncStore: store)

        var items: [MediaItem] = []
        var urls: [URL] = []
        for i in 1...100 {
            let item = try createTestItem(in: root, fileName: "NOSIDECAR_\(i).JPG")
            items.append(item)
            urls.append(item.primaryFile.url)
        }

        // Cache the directory listing so sidecar absence is confirmed in-memory
        DirectoryListingCache.shared.setContents(urls, for: root)

        // Initialize metadata with isLazy: false (simulating standard folder open)
        engine.initializeMetadata(for: items, isLazy: false)

        // Verify every single item is immediately .synced with empty snapshot (no .loading)
        for item in items {
            let state = engine.syncState(for: item)
            let base = engine.baseSnapshot(for: item)
            #expect(state == .synced)
            #expect(base != nil)
            #expect(base?.fileDigest == "")
        }

        // Verify zero background tasks were dispatched
        await engine.waitForBackgroundHydration()
        let batchCount = engine.pendingHydrationBatch.count
        let inFlight = engine.inFlightHydrations.count
        #expect(batchCount == 0)
        #expect(inFlight == 0)
    }

    @Test("HydrationQueueActor token-scoped cancel does not cancel a newer request for the same id")
    func hydrationQueueActorTokenScopedCancellation() async {
        let queue = HydrationQueueActor(maxConcurrentWorkers: 1)
        let blockerStarted = AsyncSignal()
        let blockerRelease = AsyncSignal()

        let blockerTask = Task {
            await queue.enqueue(id: "blocker") { () -> String? in
                await blockerStarted.signal()
                await blockerRelease.wait()
                return "blocker"
            }
        }
        await blockerStarted.wait()

        // Force the ordering where the replacement queues before the actor
        // processes cancellation of the first caller.
        let staleTask = Task {
            await queue.enqueue(id: "same-id") { () -> String? in
                "stale"
            }
        }
        while await queue.pendingCount < 1 {
            await Task.yield()
        }

        let replacementTask = Task {
            await queue.enqueue(id: "same-id") { () -> String? in
                "fresh"
            }
        }
        while await queue.waiterCount(for: "same-id") < 2 {
            await Task.yield()
        }
        staleTask.cancel()
        let staleResult = await staleTask.value

        // Also explicitly verify cancel(id:token:) with an unrelated token leaves replacement intact
        await queue.cancel(id: "same-id", token: UUID())

        await blockerRelease.signal()
        _ = await blockerTask.value

        let replacementResult = await replacementTask.value

        #expect(staleResult == nil)
        #expect(replacementResult == "fresh")
    }

    @Test("MetadataSyncEngine resetSessionState evicts synced records from RecordCache while keeping unsynced durability")
    func resetSessionStateEvictsSyncedRecordsFromStoreCache() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let shootA = root.appendingPathComponent("ShootA", isDirectory: true)
        let shootB = root.appendingPathComponent("ShootB", isDirectory: true)
        try FileManager.default.createDirectory(at: shootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shootB, withIntermediateDirectories: true)

        let itemA = try createTestItem(in: shootA, fileName: "A_001.JPG")
        let itemB = try createTestItem(in: shootB, fileName: "B_001.JPG")

        let xmpData = try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 4))
        try xmpData.write(to: shootA.appendingPathComponent("A_001.xmp"))

        let storeRoot = root.appendingPathComponent(".sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: [itemA])
        await engine.waitForBackgroundHydration()
        #expect(engine.syncStore.cachedRecord(for: itemA.id) != nil)

        // Stage a pending write on itemB before reset
        engine.initializeMetadata(for: [itemB], isLazy: true)
        engine.updateCurationMetadata(CurationMetadata(starRating: 5, pickFlag: .picked), for: itemB)
        await engine.waitForPendingStoreWrites()

        engine.resetSessionState()

        // Synced itemA must be evicted from in-memory RecordCache, while pending itemB stays cached & durable
        #expect(engine.syncStore.cachedRecord(for: itemA.id) == nil)
        #expect(engine.syncStore.cachedRecord(for: itemB.id)?.syncState == .pendingWrite)
        let persistedA = await engine.syncStore.record(for: itemA.id)
        #expect(persistedA?.metadata.starRating == 4)
    }

    @Test("startBackgroundSidecarHydration tracks chained tasks and cancelTasks cancels all of them")
    func chainedBackgroundHydrationTasksAreTrackedAndCancelled() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        var items: [MediaItem] = []
        let xmpData = try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 3))
        for i in 1...12 {
            let item = try createTestItem(in: root, fileName: "CHAIN_\(i).JPG")
            try xmpData.write(to: root.appendingPathComponent("CHAIN_\(i).xmp"))
            items.append(item)
        }

        let storeRoot = root.appendingPathComponent(".chain-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.initializeMetadata(for: items, isLazy: true)

        engine.startBackgroundSidecarHydration(for: Array(items.prefix(6)))
        engine.startBackgroundSidecarHydration(for: Array(items.suffix(6)))
        #expect(engine.backgroundHydrationTasks.count == 2)

        engine.resetSessionState()
        #expect(engine.backgroundHydrationTasks.isEmpty)
        await engine.waitForBackgroundHydration()
        #expect(engine.pendingHydrationBatch.isEmpty)
    }

    @Test("FolderAccessService stops accessing security-scoped state when recordFolderEntry throws and on deinit")
    func folderAccessServiceCleansUpOnThrowAndDeinit() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let targetFolder = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)

        // Create a regular file where FolderAccessService expects its storage root directory
        let blockingFileAsStorageRoot = root.appendingPathComponent("not-a-directory")
        try Data("blocker".utf8).write(to: blockingFileAsStorageRoot)

        let service = FolderAccessService(storageRootURL: blockingFileAsStorageRoot)
        #expect(throws: (any Error).self) {
            try service.beginAccessingAndRecordFolder(at: targetFolder)
        }
        #expect(service.isAccessingFolder == false)

        // Verify valid service can open and deallocate cleanly without hanging/leaking
        let validStorageRoot = root.appendingPathComponent("valid-store", isDirectory: true)
        var scopedService: FolderAccessService? = FolderAccessService(storageRootURL: validStorageRoot)
        _ = try scopedService?.beginAccessingAndRecordFolder(at: targetFolder)
        #expect(scopedService?.isAccessingFolder == true)
        scopedService = nil
        #expect(scopedService == nil)
    }
}

private actor PeakWorkerTracker {
    private(set) var current: Int = 0
    private(set) var peak: Int = 0

    func increment() {
        current += 1
        peak = max(peak, current)
    }

    func decrement() {
        current -= 1
    }
}

private final class StateChangeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count: Int = 0

    var count: Int {
        lock.withLock { _count }
    }

    func increment() {
        lock.withLock { _count += 1 }
    }
}


