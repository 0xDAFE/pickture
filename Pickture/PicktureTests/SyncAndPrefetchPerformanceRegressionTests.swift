import Foundation
import Testing
@testable import Pickture

@Suite("Sync and Prefetch Performance Regression Tests")
struct SyncAndPrefetchPerformanceRegressionTests {

    private func makeTemporaryDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SyncPrefetchPerfTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makePhotoItem(in dir: URL, fileName: String, createFile: Bool = true) throws -> MediaItem {
        let url = dir.appendingPathComponent(fileName)
        if createFile {
            try Data("jpg".utf8).write(to: url)
        }
        let file = MediaFile(url: url, formatKind: .raster)
        return MediaItem(
            id: url.standardizedFileURL.path,
            baseName: (fileName as NSString).deletingPathExtension,
            directoryURL: dir.standardizedFileURL,
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: file,
            mediaPair: nil,
            sidecarURL: nil
        )
    }

    private func makePairItem(in dir: URL, baseName: String) -> MediaItem {
        let rawURL = dir.appendingPathComponent("\(baseName).ARW").standardizedFileURL
        let jpgURL = dir.appendingPathComponent("\(baseName).JPG").standardizedFileURL
        let rawFile = MediaFile(url: rawURL, formatKind: .raw)
        let jpgFile = MediaFile(url: jpgURL, formatKind: .raster)
        let pair = MediaPair(rawFile: rawFile, rasterFile: jpgFile)
        return MediaItem(
            id: "\(dir.standardizedFileURL.path)#pair:\(baseName.lowercased())",
            baseName: baseName,
            directoryURL: dir.standardizedFileURL,
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: jpgFile,
            mediaPair: pair,
            sidecarURL: nil
        )
    }

    private func makeVideoItem(in dir: URL, baseName: String) -> MediaItem {
        let url = dir.appendingPathComponent("\(baseName).MOV").standardizedFileURL
        let file = MediaFile(url: url, formatKind: .video)
        return MediaItem(
            id: url.path,
            baseName: baseName,
            directoryURL: dir.standardizedFileURL,
            relativeDirectoryPath: "",
            kind: .video,
            primaryFile: file,
            mediaPair: nil,
            sidecarURL: nil
        )
    }

    /// Synchronous barrier proving multiple blocking worker jobs overlap concurrently off-actor.
    ///
    /// Safety invariant: all mutable state (`activeCount`, `arrivedCount`, `maxActiveCount`, `didTimeout`)
    /// is read and written exclusively while holding `condition`. Used only in this test file to
    /// synchronize synchronous `BlockingIOExecutor.run` closures where `actor` isolation cannot be awaited;
    /// remove only if this test no longer needs a synchronous cross-thread rendezvous.
    private final class ConcurrencyBarrier: @unchecked Sendable {
        private let condition = NSCondition()
        private let expectedCount: Int
        private let timeout: TimeInterval
        private var activeCount = 0
        private var arrivedCount = 0
        private var maxActiveCount = 0
        private var didTimeout = false

        init(expectedCount: Int, timeout: TimeInterval) {
            self.expectedCount = expectedCount
            self.timeout = timeout
        }

        func enterAndWait() -> Bool {
            condition.lock()
            activeCount += 1
            arrivedCount += 1
            if activeCount > maxActiveCount {
                maxActiveCount = activeCount
            }

            if arrivedCount >= expectedCount {
                condition.broadcast()
                let succeeded = !didTimeout
                activeCount -= 1
                condition.unlock()
                return succeeded
            }

            let deadline = Date(timeIntervalSinceNow: timeout)
            while arrivedCount < expectedCount && !didTimeout {
                if !condition.wait(until: deadline) {
                    if arrivedCount < expectedCount {
                        didTimeout = true
                        condition.broadcast()
                    }
                    break
                }
            }

            let succeeded = !didTimeout && arrivedCount >= expectedCount
            activeCount -= 1
            condition.unlock()
            return succeeded
        }

        var maxActive: Int {
            condition.lock()
            defer { condition.unlock() }
            return maxActiveCount
        }
    }

    // MARK: - P0-1 & P0-4: Off-Actor Concurrency & Off-MainActor I/O

    @Test("HydrationQueueActor runs 4 blocking jobs concurrently off-actor via barrier")
    func hydrationQueueActorRunsConcurrentlyOffActor() async {
        let workerCount = 4
        let queue = HydrationQueueActor(maxConcurrentWorkers: workerCount)
        let barrier = ConcurrencyBarrier(expectedCount: workerCount, timeout: 5.0)

        await withTaskGroup(of: (index: Int, reachedBarrier: Bool)?.self) { group in
            for idx in 0..<workerCount {
                group.addTask {
                    await queue.enqueue(id: "concurrent_\(idx)") { () -> (index: Int, reachedBarrier: Bool)? in
                        await BlockingIOExecutor.run(qos: .userInitiated) {
                            let reachedBarrier = barrier.enterAndWait()
                            return (index: idx, reachedBarrier: reachedBarrier)
                        }
                    }
                }
            }
            var completed = 0
            var timedOutCount = 0
            for await value in group {
                if let value {
                    completed += 1
                    if !value.reachedBarrier {
                        timedOutCount += 1
                    }
                }
            }
            #expect(completed == workerCount)
            #expect(timedOutCount == 0, "Expected all \(workerCount) blocking jobs to reach barrier before timeout")
        }

        #expect(barrier.maxActive == workerCount, "Expected \(workerCount) concurrent active workers, got \(barrier.maxActive)")
    }

    @Test("SidecarCodec and MetadataSyncEngine async I/O execute off @MainActor")
    @MainActor
    func sidecarAndSyncIOExecuteOffMainActor() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }

        let item = try makePhotoItem(in: root, fileName: "MAIN_CHECK.JPG")
        let xmpURL = root.appendingPathComponent("MAIN_CHECK.xmp")
        let initialData = try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 2))
        try initialData.write(to: xmpURL)
        DirectoryListingCache.shared.setContents([item.primaryFile.url, xmpURL], for: root)

        // Verify direct calls from @MainActor hop off MainActor via @concurrent + BlockingIOExecutor
        let readResult = await SidecarCodec.readDataAsync(from: xmpURL)
        #expect(readResult == initialData)

        let writeResult = try await SidecarCodec.writeWithResult(
            curation: CurationMetadata(starRating: 4, pickFlag: .picked),
            for: item,
            prefetchedReadURL: xmpURL,
            prefetchedReadData: initialData
        )
        #expect(writeResult.writtenURLs.count == 1)
        let writtenBytes = try #require(writeResult.primaryWrittenData)
        #expect(try SidecarCodec.parse(data: writtenBytes).curation.starRating == 4)

        let flushOutcome = try await MetadataSyncEngine.performDiskFlush(
            item: item,
            pendingCuration: CurationMetadata(starRating: 5, pickFlag: .picked),
            base: BaseSnapshot(
                metadata: CurationMetadata(starRating: 4, pickFlag: .picked),
                fileDigest: SidecarCodec.computeDigest(for: writtenBytes)
            )
        )
        if case .success(let newBase) = flushOutcome {
            #expect(newBase.metadata.starRating == 5)
            #expect(!newBase.fileDigest.isEmpty)
        } else {
            Issue.record("Expected clean flush success")
        }

        let storeRoot = root.appendingPathComponent(".sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.initializeMetadata(for: [item], isLazy: true)
        await engine.resetMetadataSyncStore()
        #expect(engine.syncState(for: item) == .synced)
        #expect(engine.curationMetadata(for: item).starRating == 5)
    }

    // MARK: - P0-3: O(1) initializeMetadata & Zero Empty SQLite Rows

    @Test("initializeMetadata resolves 2,000 RAW+JPG pairs without sidecars in < 50ms with 0 empty SQLite rows")
    @MainActor
    func initializeMetadata2000PairsUnder50msAndZeroEmptyRows() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }

        let pairCount = 2_000
        var items: [MediaItem] = []
        items.reserveCapacity(pairCount)
        var listingURLs: [URL] = []
        listingURLs.reserveCapacity(pairCount * 2)

        for i in 0..<pairCount {
            let base = String(format: "DSC_%05d", i)
            let pairItem = makePairItem(in: root, baseName: base)
            items.append(pairItem)
            if let pair = pairItem.mediaPair {
                listingURLs.append(pair.rawFile.url)
                listingURLs.append(pair.rasterFile.url)
            }
        }
        DirectoryListingCache.shared.setContents(listingURLs, for: root)

        let storeRoot = root.appendingPathComponent(".sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)

        let start = ContinuousClock.now
        engine.initializeMetadata(for: items, isLazy: false)
        let elapsed = ContinuousClock.now - start
        let elapsedMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1e15

        #expect(elapsedMs < 50.0, "Expected 2,000-pair initializeMetadata < 50ms, got \(elapsedMs)ms")
        #expect(engine.loadingItemsCount == 0)
        #expect(engine.pendingWritesCount == 0)
        #expect(engine.syncSummaryState == .synced)

        // All items resolved strictly in-memory with empty snapshot
        #expect(engine.syncState(for: items[0]) == .synced)
        #expect(engine.baseSnapshot(for: items[0])?.fileDigest == "")
        #expect(engine.syncState(for: items[pairCount - 1]) == .synced)
        #expect(engine.baseSnapshot(for: items[pairCount - 1])?.fileDigest == "")

        // Verify 0 empty rows persisted to SQLite
        await engine.waitForPendingStoreWrites()
        await engine.waitForBackgroundHydration()
        let persistedRows = await engine.syncStore.allRecords()
        #expect(persistedRows.isEmpty, "Expected 0 empty SQLite rows, got \(persistedRows.count)")
    }

    // MARK: - P1-2: Mid-Flush Re-Edit Self-Conflict Fix & needsHydration Flush Guard

    @Test("Mid-flush re-edit (3 stars -> 5 stars) settles cleanly to synced with 5 stars and no false self-conflict")
    @MainActor
    func midFlushReEditDoesNotTriggerSelfConflict() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }

        let item = try makePhotoItem(in: root, fileName: "REEDIT.JPG")
        let xmpURL = root.appendingPathComponent("REEDIT.xmp")
        let initialData = try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 1))
        try initialData.write(to: xmpURL)
        DirectoryListingCache.shared.setContents([item.primaryFile.url, xmpURL], for: root)

        let storeRoot = root.appendingPathComponent(".sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: [item], isLazy: false)
        await engine.waitForBackgroundHydration()

        #expect(engine.syncState(for: item) == .synced)
        #expect(engine.curationMetadata(for: item).starRating == 1)

        // Stage 3 stars and deterministically re-edit to 5 stars the exact instant the 3-star flush
        // enters .loading (after pendingCuration = 3 stars has been captured for disk flush).
        engine.updateCurationMetadata(CurationMetadata(starRating: 3, pickFlag: .picked), for: item)

        var didReEditMidFlush = false
        engine.onStateChange = {
            if !didReEditMidFlush && engine.flushingItemIDs.contains(item.id) && engine.syncState(for: item) == .loading {
                didReEditMidFlush = true
                engine.updateCurationMetadata(CurationMetadata(starRating: 5, pickFlag: .picked), for: item)
            }
        }

        await engine.flushPendingWrites(in: [item])

        #expect(didReEditMidFlush == true)
        // Must settle cleanly to .synced with 5 stars and ZERO conflict!
        #expect(engine.syncState(for: item) == .synced)
        #expect(engine.conflict(for: item) == nil)
        #expect(engine.conflictedItemsCount == 0)
        #expect(engine.curationMetadata(for: item).starRating == 5)

        let diskData = try Data(contentsOf: xmpURL)
        let parsed = try SidecarCodec.parse(data: diskData)
        #expect(parsed.curation.starRating == 5)
        #expect(parsed.curation.pickFlag == .picked)
    }

    @Test("needsHydration returns false while item is flushing and hydrateMetadata early-returns")
    @MainActor
    func needsHydrationIsFalseDuringWriteFlush() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }

        let item = try makePhotoItem(in: root, fileName: "FLUSH_GUARD.JPG")
        let xmpURL = root.appendingPathComponent("FLUSH_GUARD.xmp")
        try SidecarCodec.update(xmlData: nil, with: CurationMetadata(starRating: 1)).write(to: xmpURL)
        DirectoryListingCache.shared.setContents([item.primaryFile.url, xmpURL], for: root)

        let storeRoot = root.appendingPathComponent(".sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: [item], isLazy: true)

        // Initially awaiting lazy hydration -> needsHydration MUST be true
        #expect(engine.syncState(for: item) == .loading)
        #expect(engine.needsHydration(forItemID: item.id) == true)

        await engine.hydrateMetadata(for: item)
        #expect(engine.syncState(for: item) == .synced)
        #expect(engine.needsHydration(forItemID: item.id) == false)

        // Stage write and deterministically observe .loading transition via onStateChange (zero polling races)
        engine.updateCurationMetadata(CurationMetadata(starRating: 4), for: item)

        var observedFlushingLoadingState = false
        var needsHydrationDuringFlush = true
        var hydrationTaskDuringFlush: Task<Void, Never>? = nil
        engine.onStateChange = {
            if engine.syncState(for: item) == .loading {
                observedFlushingLoadingState = true
                needsHydrationDuringFlush = engine.needsHydration(forItemID: item.id)
                if hydrationTaskDuringFlush == nil {
                    hydrationTaskDuringFlush = Task { @MainActor in
                        await engine.hydrateMetadata(for: item)
                    }
                }
            }
        }

        await engine.flushPendingWrites(in: [item])
        await hydrationTaskDuringFlush?.value

        #expect(observedFlushingLoadingState == true)
        #expect(needsHydrationDuringFlush == false)
        #expect(engine.inFlightHydrations[item.id] == nil)
        #expect(engine.syncState(for: item) == .synced)
        #expect(engine.curationMetadata(for: item).starRating == 4)
        #expect(engine.flushingItemIDs.isEmpty)
        #expect(engine.needsHydration(forItemID: item.id) == false)
    }

    @Test("SidecarCodec classifies transient SMB/network errors as retryable while failing fast on permission errors")
    func transientNetworkErrorClassification() {
        let timedOut = NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.Code.ETIMEDOUT.rawValue))
        let connReset = NSError(
            domain: NSCocoaErrorDomain,
            code: 512,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.Code.ECONNRESET.rawValue))]
        )
        let hostUnreachable = NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.Code.EHOSTUNREACH.rawValue))
        let permDenied = NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXError.Code.EACCES.rawValue))

        #expect(SidecarCodec.isTransientNetworkError(timedOut))
        #expect(SidecarCodec.isRetryableWriteError(timedOut))
        #expect(SidecarCodec.isTransientNetworkError(connReset))
        #expect(SidecarCodec.isRetryableWriteError(connReset))
        #expect(SidecarCodec.isTransientNetworkError(hostUnreachable))
        #expect(!SidecarCodec.isTransientNetworkError(permDenied))
        #expect(!SidecarCodec.isRetryableWriteError(permDenied))
    }

    // MARK: - P1-3: O(1) Sync Counters, Batched SQLite & PreparedFilterCriteria

    @Test("O(1) sync counters stay exact across transitions and 1,000 summary reads complete in < 2ms at N=5,000")
    @MainActor
    func o1SyncCountersAndResetSessionState() async throws {
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }

        let count = 5_000
        var items: [MediaItem] = []
        items.reserveCapacity(count)
        var urls: [URL] = []
        urls.reserveCapacity(count)
        for i in 0..<count {
            let item = try makePhotoItem(in: root, fileName: String(format: "CNT_%05d.JPG", i), createFile: false)
            items.append(item)
            urls.append(item.primaryFile.url)
        }
        DirectoryListingCache.shared.setContents(urls, for: root)

        let storeRoot = root.appendingPathComponent(".sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: items, isLazy: true)

        #expect(engine.pendingWritesCount == 0)
        #expect(engine.conflictedItemsCount == 0)
        #expect(engine.syncErrorItemsCount == 0)
        #expect(engine.loadingItemsCount == 0)
        #expect(engine.syncSummaryState == .synced)

        // Stage 10 pending writes
        for i in 0..<10 {
            engine.updateCurationMetadata(CurationMetadata(starRating: 4), for: items[i])
        }
        #expect(engine.pendingWritesCount == 10)
        #expect(engine.syncSummaryState == .pendingWrite)
        #expect(engine.syncSummaryBadgeText == "10 Pending")

        // Benchmark 1,000 summary state + badge text reads at N=5,000
        let start = ContinuousClock.now
        var checksum = 0
        for _ in 0..<1_000 {
            if engine.syncSummaryState == .pendingWrite {
                checksum += engine.syncSummaryBadgeText.count
            }
        }
        let elapsed = ContinuousClock.now - start
        let elapsedMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1e15
        #expect(checksum > 0)
        #expect(elapsedMs < 5.0, "Expected 1,000 O(1) summary reads < 5ms, got \(elapsedMs)ms")

        // Verify resetSessionState() clears all per-folder state and counters cleanly (P1-5)
        engine.resetSessionState()
        #expect(engine.syncStateByItemID.isEmpty)
        #expect(engine.metadataByItemID.isEmpty)
        #expect(engine.baseSnapshotByItemID.isEmpty)
        #expect(engine.conflictsByItemID.isEmpty)
        #expect(engine.flushingItemIDs.isEmpty)
        #expect(engine.pendingWritesCount == 0)
        #expect(engine.conflictedItemsCount == 0)
        #expect(engine.syncErrorItemsCount == 0)
        #expect(engine.loadingItemsCount == 0)
        #expect(engine.syncSummaryState == .synced)
        #expect(engine.syncSummaryBadgeText == "Synced")
    }

    @Test("MetadataSyncStore batched transaction writes persist across cold restart")
    func metadataSyncStoreBatchedWritesPersist() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let storeRoot = root.appendingPathComponent(".batch-store", isDirectory: true)
        let store1 = MetadataSyncStore(storeDirectoryURL: storeRoot)

        let snapEntries = (0..<200).map { i in
            (
                itemID: "ITEM_\(i)",
                snapshot: BaseSnapshot(metadata: CurationMetadata(starRating: StarRating((i % 5) + 1)), fileDigest: "dig_\(i)"),
                exif: ExifMetadata(cameraModel: "Sony A1") as ExifMetadata?
            )
        }
        await store1.recordBaseSnapshotBatch(snapEntries)

        let exifEntries = (0..<200).map { i in
            (
                itemID: "ITEM_\(i)",
                exif: ExifMetadata(lensModel: "FE 35mm F1.4 GM")
            )
        }
        await store1.recordExifBatch(exifEntries)

        // Cold restart verifies SQLite durability & single-JSONDecoder loadInitialRecords
        let store2 = MetadataSyncStore(storeDirectoryURL: storeRoot)
        let all = await store2.allRecords()
        #expect(all.count == 200)
        let sample = try #require(all["ITEM_42"])
        #expect(sample.metadata.starRating == StarRating((42 % 5) + 1))
        #expect(sample.exif?.cameraModel == "Sony A1")
        #expect(sample.exif?.lensModel == "FE 35mm F1.4 GM")
    }

    @Test("PreparedFilterCriteria matches accurately and evaluates 5,000 items quickly")
    func preparedFilterCriteriaAccuracyAndSpeed() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        var items: [MediaItem] = []
        items.reserveCapacity(5_000)
        for i in 0..<5_000 {
            let name = (i % 100 == 0) ? "HERO_\(i).JPG" : "IMG_\(i).JPG"
            items.append(try makePhotoItem(in: root, fileName: name, createFile: false))
        }

        let criteria = FilterCriteria(
            searchQuery: "  hero_  ",
            starRatingFilter: .minimum(3),
            pickFlags: [.picked]
        )
        let prepared = criteria.prepared()
        let metaMatch = CurationMetadata(starRating: 4, pickFlag: .picked)
        let metaNoMatch = CurationMetadata(starRating: 2, pickFlag: .picked)

        #expect(prepared.matches(item: items[0], metadata: metaMatch, exif: nil, syncState: .synced) == true)
        #expect(prepared.matches(item: items[0], metadata: metaNoMatch, exif: nil, syncState: .synced) == false)
        #expect(prepared.matches(item: items[1], metadata: metaMatch, exif: nil, syncState: .synced) == false)

        let start = ContinuousClock.now
        var matchCount = 0
        for item in items {
            if prepared.matches(item: item, metadata: metaMatch, exif: nil, syncState: .synced) {
                matchCount += 1
            }
        }
        let elapsed = ContinuousClock.now - start
        let elapsedMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1e15

        #expect(matchCount == 50)
        #expect(elapsedMs < 50.0, "Expected 5,000 PreparedFilterCriteria evaluations < 50ms, got \(elapsedMs)ms")
    }

    // MARK: - P1-6: PrefetchCoordinator Video Skip & PreviewSource Invalidation

    @Test("PrefetchCoordinator skips .video items during directional lookahead and idle warming")
    func prefetchCoordinatorSkipsVideoItems() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let items: [MediaItem] = [
            try makePhotoItem(in: root, fileName: "P0.JPG", createFile: false),
            makeVideoItem(in: root, baseName: "V1"),
            try makePhotoItem(in: root, fileName: "P2.JPG", createFile: false),
            makeVideoItem(in: root, baseName: "V3"),
            try makePhotoItem(in: root, fileName: "P4.JPG", createFile: false)
        ]

        let fetched = LockedArray<String>()
        let coordinator = PrefetchCoordinator(
            baselineWorkerCount: 2,
            maxWorkerCount: 4,
            configuredLookaheadDepth: 4,
            idleDelayNanoseconds: 20_000_000,
            cacheCapacityProvider: { 50 },
            isItemCached: { _, _ in false },
            previewFetcher: { item, _ in
                fetched.append(item.baseName)
            }
        )

        await coordinator.navigate(selectedID: items[0].id, visibleItems: items, previewSource: .preferRaster, selectedIndex: 0)
        await coordinator.waitForPendingTasks()
        await coordinator.waitForIdleWarming()

        let names = fetched.elements
        #expect(!names.contains("V1"))
        #expect(!names.contains("V3"))
        #expect(names.contains("P2"))
        await coordinator.cancelAll()
    }

    @Test("PrefetchCoordinator cancels stale PreviewSource tasks and schedules new source on toggle")
    func prefetchCoordinatorInvalidatesOnPreviewSourceSwitch() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let items = (0..<6).map { makePairItem(in: root, baseName: "PAIR_\($0)") }
        let fetchedSources = LockedArray<String>()

        let coordinator = PrefetchCoordinator(
            baselineWorkerCount: 2,
            maxWorkerCount: 4,
            configuredLookaheadDepth: 2,
            idleDelayNanoseconds: 5_000_000_000,
            cacheCapacityProvider: { 50 },
            isItemCached: { _, _ in false },
            previewFetcher: { item, source in
                if source == .preferRaster {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                guard !Task.isCancelled else { return }
                fetchedSources.append("\(item.baseName)#\(source.rawValue)")
            }
        )

        // Start prefetch in .preferRaster on item 2
        await coordinator.navigate(selectedID: items[2].id, visibleItems: items, previewSource: .preferRaster, selectedIndex: 2)
        #expect(await coordinator.activeTaskCount > 0)

        // Toggle previewSource to .preferRAW while staying on the SAME selected item 2
        await coordinator.navigate(selectedID: items[2].id, visibleItems: items, previewSource: .preferRAW, selectedIndex: 2)
        await coordinator.waitForPendingTasks()

        let results = fetchedSources.elements
        #expect(results.contains("PAIR_3#preferRAW"))
        #expect(!results.contains("PAIR_3#preferRaster"))
        await coordinator.cancelAll()
    }

    // MARK: - Review Findings Regression Tests

    @Test("Flush finishing after resetSessionState does not leak Folder A snapshots or sync state into Folder B")
    @MainActor
    func flushFinishingAfterResetSessionStateDoesNotLeakIntoNewFolder() async throws {
        let rootA = try makeTemporaryDirectory()
        let rootB = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: rootA)
            DirectoryListingCache.shared.clear(for: rootB)
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }

        let itemA = try makePhotoItem(in: rootA, fileName: "FOLDER_A.JPG")
        let itemB = try makePhotoItem(in: rootB, fileName: "FOLDER_B.JPG")

        let storeRoot = rootA.appendingPathComponent(".sync-store", isDirectory: true)
        let engine = MetadataSyncEngine(storeDirectoryURL: storeRoot)
        engine.isSyncSuspended = true
        DirectoryListingCache.shared.setContents([itemA.primaryFile.url], for: rootA)
        engine.initializeMetadata(for: [itemA], isLazy: true)
        engine.updateCurationMetadata(CurationMetadata(starRating: 5, pickFlag: .picked), for: itemA)

        // Deterministically switch folders (resetSessionState + initialize Folder B) the instant
        // itemA's flush enters .loading while performDiskFlush is still in flight.
        var didSwitchFoldersMidFlush = false
        engine.onStateChange = {
            if !didSwitchFoldersMidFlush && engine.syncState(for: itemA) == .loading {
                didSwitchFoldersMidFlush = true
                engine.resetSessionState()
                DirectoryListingCache.shared.setContents([itemB.primaryFile.url], for: rootB)
                engine.initializeMetadata(for: [itemB], isLazy: true)
            }
        }

        await engine.flushPendingWrites(in: [itemA])

        #expect(didSwitchFoldersMidFlush == true)
        // Folder A's completing flush must NOT leak into Folder B's in-memory maps
        #expect(engine.baseSnapshotByItemID[itemA.id] == nil)
        #expect(engine.syncStateByItemID[itemA.id] == nil)
        #expect(engine.metadataByItemID[itemA.id] == nil)
        #expect(engine.conflictsByItemID[itemA.id] == nil)
        #expect(engine.pendingWritesCount == 0)
        #expect(engine.syncSummaryState == .synced)
        #expect(engine.syncState(for: itemB) == .synced)
    }

    @Test("HydrationQueueActor and MetadataSyncEngine coalesce background and visible-cell hydration without cancelling or duplicating reads")
    func backgroundAndVisibleCellHydrationCoalesceWithoutCancellingOrDuplicating() async throws {
        // 1. Direct HydrationQueueActor coalescing & promotion test:
        //    - Active in-flight read: background (highPriority: false) + visible cell (highPriority: true)
        //      on the same ID must execute the operation ONCE and deliver the result to BOTH waiters.
        let queue = HydrationQueueActor(maxConcurrentWorkers: 1)
        let executionCount = LockedArray<String>()
        let started = AsyncSignal()
        let release = AsyncSignal()

        let bgTask = Task {
            await queue.enqueue(id: "shared_item", highPriority: false) { () -> String? in
                executionCount.append("bg")
                await started.signal()
                await release.wait()
                return "hydrated_value"
            }
        }
        await started.wait()

        // Visible cell requests the exact same ID while bgTask is in-flight
        let cellTask = Task {
            await queue.enqueue(id: "shared_item", highPriority: true) { () -> String? in
                executionCount.append("cell_duplicate")
                return "should_not_run"
            }
        }

        // Also test LIFO promotion of a queued low-priority request behind the active blocker
        let queuedBgTask = Task {
            await queue.enqueue(id: "queued_target", highPriority: false) { () -> String? in
                executionCount.append("queued_target")
                return "promoted_value"
            }
        }
        while await queue.pendingCount < 1 {
            await Task.yield()
        }
        let queuedOtherTask = Task {
            await queue.enqueue(id: "other_item", highPriority: false) { () -> String? in
                executionCount.append("other_item")
                return "other_value"
            }
        }
        while await queue.pendingCount < 2 {
            await Task.yield()
        }
        // Visible cell arrives for "queued_target" -> promotes to front & coalesces without duplicating
        let promotedCellTask = Task {
            await queue.enqueue(id: "queued_target", highPriority: true) { () -> String? in
                executionCount.append("promoted_duplicate")
                return "should_not_run"
            }
        }

        // Wait deterministically until both visible-cell callers have coalesced onto the existing entries
        while true {
            let sharedWaiters = await queue.waiterCount(for: "shared_item")
            let queuedWaiters = await queue.waiterCount(for: "queued_target")
            if sharedWaiters >= 2 && queuedWaiters >= 2 { break }
            await Task.yield()
        }

        await release.signal()

        let bgResult = await bgTask.value
        let cellResult = await cellTask.value
        let queuedBgResult = await queuedBgTask.value
        let promotedCellResult = await promotedCellTask.value
        _ = await queuedOtherTask.value

        #expect(bgResult == "hydrated_value")
        #expect(cellResult == "hydrated_value")
        #expect(queuedBgResult == "promoted_value")
        #expect(promotedCellResult == "promoted_value")

        let runs = executionCount.elements
        #expect(runs.filter { $0 == "bg" || $0 == "cell_duplicate" } == ["bg"])
        #expect(runs.filter { $0 == "queued_target" || $0 == "promoted_duplicate" } == ["queued_target"])

        // 2. End-to-end MetadataSyncEngine concurrent startBackgroundSidecarHydration + hydrateMetadata
        let root = try makeTemporaryDirectory()
        defer {
            DirectoryListingCache.shared.clear(for: root)
            try? FileManager.default.removeItem(at: root)
        }
        let item = try makePhotoItem(in: root, fileName: "COALESCE.JPG")
        let xmpURL = root.appendingPathComponent("COALESCE.xmp")
        let expected = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .green)
        try SidecarCodec.update(xmlData: nil, with: expected).write(to: xmpURL)
        DirectoryListingCache.shared.setContents([item.primaryFile.url, xmpURL], for: root)

        let storeRoot = root.appendingPathComponent(".sync-store", isDirectory: true)
        let engine = await MetadataSyncEngine(storeDirectoryURL: storeRoot)
        await engine.initializeMetadata(for: [item], isLazy: true)

        await MainActor.run {
            engine.startBackgroundSidecarHydration(for: [item])
        }
        await engine.hydrateMetadata(for: item)
        await engine.waitForBackgroundHydration()

        #expect(await engine.syncState(for: item) == .synced)
        #expect(await engine.curationMetadata(for: item) == expected)
    }
}
