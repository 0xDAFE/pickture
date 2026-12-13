import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import Pickture

@MainActor
@Suite("UI Responsiveness & MainActor Performance Regression Tests")
struct UIResponsivenessPerformanceRegressionTests {

    private func makeTemporaryDirectory(prefix: String = "PicktureUIPerf") throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func writeSampleJPEG(
        to url: URL,
        width: Int = 32,
        height: Int = 24,
        cameraModel: String? = nil,
        lensModel: String? = nil,
        dateTimeOriginal: String? = nil
    ) throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.setFillColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1.0)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let cgImage = context.makeImage() else {
            throw CocoaError(.fileWriteUnknown)
        }

        var properties: [CFString: Any] = [:]
        if let cameraModel {
            properties[kCGImagePropertyTIFFDictionary] = [
                kCGImagePropertyTIFFModel: cameraModel
            ]
        }
        var exifDict: [CFString: Any] = [:]
        if let lensModel {
            exifDict[kCGImagePropertyExifLensModel] = lensModel
        }
        if let dateTimeOriginal {
            exifDict[kCGImagePropertyExifDateTimeOriginal] = dateTimeOriginal
        }
        if !exifDict.isEmpty {
            properties[kCGImagePropertyExifDictionary] = exifDict
        }

        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // MARK: - P1-3: O(1) Cached Facets & O(1) selectedItem on 5,000 MediaItems

    @Test("N=5,000 cached camera/lens facets read in <0.2ms and 200x selectedItem tail lookup completes in <1ms")
    func fiveThousandItemsCachedFacetsAndSelectedItemAreO1() async throws {
        let root = try makeTemporaryDirectory(prefix: "PicktureUI5K")
        let mediaDir = root.appendingPathComponent("Shoot", isDirectory: true)
        let storeDir = root.appendingPathComponent(".store", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let itemCount = 5_000
        let emptyByte = Data("x".utf8)
        for i in 0..<itemCount {
            let fileURL = mediaDir.appendingPathComponent(String(format: "DSC_%05d.JPG", i))
            try emptyByte.write(to: fileURL)
        }

        let session = CullingSession(storageRootURL: storeDir)
        session.isSyncSuspended = true
        try await session.openFolderAsync(at: mediaDir, lazySidecars: true)
        #expect(session.items.count == itemCount)

        // Seed facets incrementally via onExifDiscovered (as sidecar hydration does)
        session.metadataSyncEngine.onExifDiscovered?(
            session.items[0].id,
            ExifMetadata(cameraModel: "Sony A1", lensModel: "FE 50mm F1.2 GM")
        )
        session.metadataSyncEngine.onExifDiscovered?(
            session.items[itemCount - 1].id,
            ExifMetadata(cameraModel: "Canon EOS R5", lensModel: "RF 85mm F1.2L")
        )

        #expect(session.availableCameraModels == ["Canon EOS R5", "Sony A1"])
        #expect(session.availableLensModels == ["FE 50mm F1.2 GM", "RF 85mm F1.2L"])

        // Benchmark cached facet reads (should be O(1), well under 0.2ms per read)
        let clock = ContinuousClock()
        var camerasCount = 0
        var lensesCount = 0
        let facetDuration = clock.measure {
            for _ in 0..<100 {
                camerasCount += session.availableCameraModels.count
                lensesCount += session.availableLensModels.count
            }
        }
        #expect(camerasCount == 200)
        #expect(lensesCount == 200)
        let avgFacetMs = Double(facetDuration.components.seconds) * 1000.0 / 100.0
            + Double(facetDuration.components.attoseconds) / 1e15 / 100.0
        #expect(avgFacetMs < 0.2, "Average cached facet read took \(avgFacetMs)ms (expected < 0.2ms)")

        // Benchmark 200x selectedItem at the tail of 5,000 items (worst case for O(N) linear scan)
        let tailItem = session.items[itemCount - 1]
        session.selectedItemID = tailItem.id
        var resolvedTailMatches = 0
        let selectedDuration = clock.measure {
            for _ in 0..<200 {
                if session.selectedItem?.id == tailItem.id {
                    resolvedTailMatches += 1
                }
            }
        }
        #expect(resolvedTailMatches == 200)
        let selectedTotalMs = Double(selectedDuration.components.seconds) * 1000.0
            + Double(selectedDuration.components.attoseconds) / 1e15
        #expect(selectedTotalMs < 1.0, "200x selectedItem took \(selectedTotalMs)ms (expected < 1ms)")

        _ = await session.closeFolder(force: true)
    }

    // MARK: - P1-3: No Duplicate recomputeCullingSequence & Epsilon-Guarded Aspect Ratios

    @Test("openFolderAsync performs a single recomputeCullingSequence per batch and epsilon-guards thumbnailAspectRatios")
    func singleRecomputeOnOpenAndEpsilonGuardedAspectRatios() async throws {
        let root = try makeTemporaryDirectory(prefix: "PicktureUIRecompute")
        let mediaDir = root.appendingPathComponent("Shoot", isDirectory: true)
        let storeDir = root.appendingPathComponent(".store", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for i in 1...10 {
            try Data("img".utf8).write(to: mediaDir.appendingPathComponent("IMG_\(String(format: "%04d", i)).JPG"))
        }

        let session = CullingSession(storageRootURL: storeDir)
        session.isSyncSuspended = true
        try await session.openFolderAsync(at: mediaDir, lazySidecars: true)

        #expect(session.items.count == 10)
        #expect(
            session.cullingSequenceRecomputeCount == 1,
            "Single-directory openFolderAsync should recompute CullingSequence once, got \(session.cullingSequenceRecomputeCount)"
        )

        let item = try #require(session.items.first)
        session.recordThumbnailAspectRatio(1.5, for: item)
        let mutationsAfterFirstWrite = session.thumbnailAspectRatioMutationCount
        #expect(mutationsAfterFirstWrite == 2) // scoped key + legacy key

        // Identical or within-epsilon writes (including duplicate onThumbnailLoaded callback) must NOT mutate
        session.recordThumbnailAspectRatio(1.5, for: item)
        session.recordThumbnailAspectRatio(1.5005, for: item)
        session.recordThumbnailAspectRatio(1.5, for: item.id)
        session.recordThumbnailAspectRatio(1.4995, for: item.id)
        #expect(
            session.thumbnailAspectRatioMutationCount == mutationsAfterFirstWrite,
            "Repeated or within-epsilon aspect ratio updates should not cause dictionary mutations"
        )

        // Material change (> 0.001) updates the stored ratio
        session.recordThumbnailAspectRatio(1.777, for: item)
        #expect(session.thumbnailAspectRatioMutationCount == mutationsAfterFirstWrite + 2)
        #expect(abs(session.thumbnailAspectRatio(for: item) - 1.777) < 0.0001)

        _ = await session.closeFolder(force: true)
    }

    // MARK: - P1-5: Direct Folder Switch Cleanly Resets Sync State, Facets, and Background Tasks

    @Test("Direct openFolderAsync switch clears prior folder sync errors, stale sync entries, EXIF facets, and selection")
    func directFolderSwitchClearsPriorFolderStateCleanly() async throws {
        let root = try makeTemporaryDirectory(prefix: "PicktureUISwitch")
        let folderA = root.appendingPathComponent("FolderA", isDirectory: true)
        let folderB = root.appendingPathComponent("FolderB", isDirectory: true)
        let storeDir = root.appendingPathComponent(".store", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try writeSampleJPEG(
            to: folderA.appendingPathComponent("A_001.JPG"),
            cameraModel: "FolderA Camera",
            lensModel: "FolderA Lens"
        )
        try writeSampleJPEG(
            to: folderB.appendingPathComponent("B_001.JPG"),
            cameraModel: "FolderB Camera",
            lensModel: "FolderB Lens"
        )
        try writeSampleJPEG(
            to: folderB.appendingPathComponent("B_002.JPG"),
            cameraModel: "FolderB Camera",
            lensModel: "FolderB Lens"
        )

        let session = CullingSession(storageRootURL: storeDir)
        session.isSyncSuspended = true
        try await session.openFolderAsync(at: folderA, lazySidecars: true)
        await session.waitForBackgroundExifPreloading()

        let itemA = try #require(session.items.first)
        session.selectedItemID = itemA.id
        session.setZoomLock(scale: 2.0, normalizedAnchor: CGPoint(x: 0.4, y: 0.6))
        session.setStarRating(5, for: itemA)
        #expect(session.pendingWritesCount == 1)
        #expect(session.availableCameraModels == ["FolderA Camera"])

        // Switch directly to Folder B without calling closeFolder()
        try await session.openFolderAsync(at: folderB, lazySidecars: true)
        await session.waitForBackgroundExifPreloading()

        #expect(session.currentFolderURL?.standardizedFileURL == folderB.standardizedFileURL)
        #expect(session.items.count == 2)
        #expect(session.items.allSatisfy { $0.baseName.hasPrefix("B_") })
        #expect(session.metadataSyncEngine.syncStateByItemID[itemA.id] == nil)
        #expect(session.metadataSyncEngine.syncStateByItemID.count == 2)
        #expect(session.syncSummaryState == .synced)
        #expect(session.pendingWritesCount == 0)
        #expect(session.selectedItemID == nil)
        #expect(session.zoomLockState == nil)
        #expect(!session.availableCameraModels.contains("FolderA Camera"))
        #expect(session.availableCameraModels == ["FolderB Camera"])
        #expect(session.availableLensModels == ["FolderB Lens"])

        _ = await session.closeFolder(force: true)
    }

    // MARK: - P1-6: Grid Mode Suppresses 2048px Preview Prefetch; Filmstrip Mode Enables It

    @Test("Grid view mode suppresses 2048px preview prefetch while Filmstrip mode triggers lookahead prefetch")
    func gridModeSuppressesPreviewPrefetchAndFilmstripEnablesIt() async throws {
        DecodedImageCache.shared.clear()

        let root = try makeTemporaryDirectory(prefix: "PicktureUIPrefetchMode")
        let mediaDir = root.appendingPathComponent("Shoot", isDirectory: true)
        let storeDir = root.appendingPathComponent(".store", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for i in 1...5 {
            try writeSampleJPEG(to: mediaDir.appendingPathComponent("IMG_00\(i).JPG"), width: 80, height: 60)
        }

        let session = CullingSession(storageRootURL: storeDir)
        session.isSyncSuspended = true
        try await session.openFolderAsync(at: mediaDir, lazySidecars: true)
        #expect(session.viewMode == .grid)
        #expect(session.items.count == 5)

        // Navigate in Grid mode: must NOT prefetch 2048px previews
        session.selectedItemID = session.items[0].id
        session.selectNextItem()
        #expect(session.selectedItemID == session.items[1].id)

        await Task.yield()
        try await Task.sleep(nanoseconds: 50_000_000)
        await session.prefetchCoordinator.waitForPendingTasks()

        let gridUpcoming = session.items[2]
        #expect(session.inMemoryPreviewImage(for: gridUpcoming, maxPixelSize: 2048) == nil)
        #expect(await session.cachedPreviewImage(for: gridUpcoming, maxPixelSize: 2048) == nil)

        // Switch to Filmstrip mode and navigate forward: MUST prefetch upcoming 2048px preview
        session.setViewMode(.filmstrip)
        session.selectNextItem()
        #expect(session.selectedItemID == session.items[2].id)

        await Task.yield()
        try await Task.sleep(nanoseconds: 50_000_000)
        await session.prefetchCoordinator.waitForPendingTasks()

        let filmstripUpcoming = session.items[3]
        let cachedPreview = await session.cachedPreviewImage(for: filmstripUpcoming, maxPixelSize: 2048)
        #expect(cachedPreview != nil)

        _ = await session.closeFolder(force: true)
    }

    // MARK: - P1-3: EXIF Preloading Batch Throttling

    @Test("Background EXIF preloading batches MainActor progress updates instead of hopping per item")
    func exifPreloadingBatchesMainActorUpdates() async throws {
        let root = try makeTemporaryDirectory(prefix: "PicktureUIExifBatch")
        let mediaDir = root.appendingPathComponent("Shoot", isDirectory: true)
        let storeDir = root.appendingPathComponent(".store", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let totalImages = 120
        for i in 0..<totalImages {
            try writeSampleJPEG(
                to: mediaDir.appendingPathComponent(String(format: "EXIF_%04d.JPG", i)),
                width: 16,
                height: 16,
                cameraModel: "Sony A7R V",
                lensModel: "FE 35mm F1.4 GM",
                dateTimeOriginal: "2026:10:01 12:00:00"
            )
        }

        let session = CullingSession(storageRootURL: storeDir)
        session.isSyncSuspended = true
        // Use a large time interval so flushes are driven deterministically by the 50-item batch threshold
        session.exifBatchFlushThreshold = 50
        session.exifBatchFlushIntervalNanoseconds = 5_000_000_000

        try await session.openFolderAsync(at: mediaDir, lazySidecars: true)
        await session.waitForBackgroundExifPreloading()
        await session.waitForPendingStoreWrites()

        #expect(session.isExifPreloading == false)
        #expect(session.indexedExifCount == totalImages)
        #expect(
            session.exifProgressFlushCount <= 3,
            "120 EXIF items at batch size 50 should flush at most 3 times, got \(session.exifProgressFlushCount)"
        )
        #expect(session.availableCameraModels == ["Sony A7R V"])
        #expect(session.availableLensModels == ["FE 35mm F1.4 GM"])

        let persistedRecord = await session.metadataSyncStore.record(for: session.items[0].id)
        #expect(persistedRecord?.exif?.cameraModel == "Sony A7R V")

        _ = await session.closeFolder(force: true)
    }

    // MARK: - P1-2: Cell Hydration Gate & P0-1 Async Folder Reopen

    @Test("MediaGridCellView and FilmstripThumbnailCell decouple needsHydration from syncState == .loading")
    func cellNeedsHydrationDecoupledFromFlushLoadingState() {
        let url = URL(fileURLWithPath: "/dummy/IMG_0001.JPG")
        let file = MediaFile(url: url, formatKind: .raster)
        let item = MediaItem(
            id: file.id,
            baseName: "IMG_0001",
            directoryURL: url.deletingLastPathComponent(),
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: file,
            mediaPair: nil,
            sidecarURL: nil
        )
        let curation = CurationMetadata(starRating: 4, pickFlag: .picked, colorLabel: .green)

        let flushingGridCell = MediaGridCellView(
            item: item,
            curation: curation,
            syncState: .loading,
            isSelected: false,
            needsHydration: false
        )
        let hydratingGridCell = MediaGridCellView(
            item: item,
            curation: curation,
            syncState: .loading,
            isSelected: false,
            needsHydration: true
        )
        #expect(flushingGridCell != hydratingGridCell)

        let flushingStripCell = FilmstripThumbnailCell(
            item: item,
            curation: curation,
            syncState: .loading,
            isSelected: false,
            needsHydration: false
        )
        let hydratingStripCell = FilmstripThumbnailCell(
            item: item,
            curation: curation,
            syncState: .loading,
            isSelected: false,
            needsHydration: true
        )
        #expect(flushingStripCell != hydratingStripCell)
    }

    @Test("Programmatic FilterCriteria searchQuery updates remain synchronous and use PreparedFilterCriteria")
    func programmaticSearchQueryRemainsSynchronous() async throws {
        let root = try makeTemporaryDirectory(prefix: "PicktureUISearch")
        let mediaDir = root.appendingPathComponent("Shoot", isDirectory: true)
        let storeDir = root.appendingPathComponent(".store", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("a".utf8).write(to: mediaDir.appendingPathComponent("PORTRAIT_01.JPG"))
        try Data("b".utf8).write(to: mediaDir.appendingPathComponent("LANDSCAPE_02.JPG"))

        let session = CullingSession(storageRootURL: storeDir)
        session.isSyncSuspended = true
        try await session.openFolderAsync(at: mediaDir, lazySidecars: true)

        session.filterCriteria.searchQuery = "portrait"
        #expect(session.visibleItems.count == 1)
        #expect(session.visibleItems.first?.baseName == "PORTRAIT_01")

        // Reopen recent folder via async off-MainActor bookmark wrapper
        let recent = try #require(session.recentFolders.first)
        _ = await session.closeFolder(force: true)

        try await session.reopenRecentFolderAsync(recent, lazySidecars: true)
        #expect(session.items.count == 2)

        _ = await session.closeFolder(force: true)
    }

    // MARK: - Code Review Follow-Ups: SMB EXIF Preload Gate & Superseded Discovery Cancellation

    @Test("Throttled .networkShare skips eager background EXIF preloading while High-Speed LAN and .internalSSD run it")
    func throttledNetworkShareSkipsEagerExifPreloading() async throws {
        let root = try makeTemporaryDirectory(prefix: "PicktureUISMBExifGate")
        let mediaDir = root.appendingPathComponent("Shoot", isDirectory: true)
        let storeDir = root.appendingPathComponent(".store", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for i in 1...10 {
            try writeSampleJPEG(
                to: mediaDir.appendingPathComponent("SMB_\(String(format: "%02d", i)).JPG"),
                width: 16,
                height: 16,
                cameraModel: "Leica Q3",
                lensModel: "Summilux 28mm f/1.7"
            )
        }

        let session = CullingSession(storageRootURL: storeDir)
        session.isSyncSuspended = true
        try await session.openFolderAsync(at: mediaDir, lazySidecars: true)
        await session.waitForBackgroundExifPreloading()
        // Baseline: .internalSSD eagerly preloaded EXIF on open
        #expect(session.storageVolumeProfile == .internalSSD)
        #expect(session.availableCameraModels == ["Leica Q3"])

        // Reset cached EXIF & switch to throttled .networkShare (High-Speed LAN off)
        await session.resetMetadataSyncStore()
        #expect(session.availableCameraModels.isEmpty)

        session.setStorageVolumeProfile(.networkShare)
        session.setHighSpeedLANOverride(false)
        let flushesBeforeNetworkPreload = session.exifProgressFlushCount
        session.startBackgroundExifPreloading(for: session.items)
        await session.waitForBackgroundExifPreloading()

        #expect(session.isExifPreloading == false)
        #expect(session.exifProgressFlushCount == flushesBeforeNetworkPreload)
        #expect(session.availableCameraModels.isEmpty)

        // Enabling High-Speed LAN override on .networkShare allows background EXIF preloading
        session.setHighSpeedLANOverride(true)
        await session.waitForBackgroundExifPreloading()

        #expect(session.isExifPreloading == false)
        #expect(session.indexedExifCount == 10)
        #expect(session.availableCameraModels == ["Leica Q3"])
        #expect(session.availableLensModels == ["Summilux 28mm f/1.7"])

        _ = await session.closeFolder(force: true)
    }

    @Test("Switching folders immediately cancels a superseded in-flight folder open without leaking stale items")
    func switchingFoldersCancelsSupersededDiscoveryCleanly() async throws {
        let root = try makeTemporaryDirectory(prefix: "PicktureUICancelOpen")
        let folderA = root.appendingPathComponent("LargeFolderA", isDirectory: true)
        let folderB = root.appendingPathComponent("TargetFolderB", isDirectory: true)
        let storeDir = root.appendingPathComponent(".store", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let emptyByte = Data("x".utf8)
        for sub in 0..<25 {
            let subDir = folderA.appendingPathComponent(String(format: "Sub_%02d", sub), isDirectory: true)
            try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
            for idx in 0..<20 {
                try emptyByte.write(to: subDir.appendingPathComponent(String(format: "OLD_%02d_%02d.JPG", sub, idx)))
            }
        }

        for idx in 1...3 {
            try emptyByte.write(to: folderB.appendingPathComponent("FINAL_\(idx).JPG"))
        }

        let session = CullingSession(storageRootURL: storeDir, subfolderMode: .recursive)
        session.isSyncSuspended = true

        // Launch a multi-directory open on Folder A, then immediately supersede with Folder B
        let supersededTask = Task { @MainActor in
            try? await session.openFolderAsync(at: folderA, lazySidecars: true)
        }
        await Task.yield()

        try await session.openFolderAsync(at: folderB, lazySidecars: true)
        await supersededTask.value

        #expect(session.isDiscovering == false)
        #expect(session.currentFolderURL?.standardizedFileURL == folderB.standardizedFileURL)
        #expect(session.items.count == 3)
        #expect(session.items.allSatisfy { $0.baseName.hasPrefix("FINAL_") })
        #expect(session.metadataSyncEngine.syncStateByItemID.count == 3)
        #expect(session.lastErrorMessage == nil)

        _ = await session.closeFolder(force: true)
    }
}
