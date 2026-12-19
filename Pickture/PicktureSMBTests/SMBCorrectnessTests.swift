import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct SMBCorrectnessTests {
    enum Scenario: String, CaseIterable, Sendable {
        case disconnect, editDuringWrite, conflictAndReview, deletion, journalRecovery, merge
    }

    @Test(arguments: ["loopback", "500ms"], Scenario.allCases)
    func sync(profile: String, scenario: Scenario) async throws {
        let fixture = SMBFixture()
        let store = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: store) }
        do {
            let root = try await fixture.start(profile: profile)
            defer { DirectoryListingCache.shared.clear(for: root) }
            let file = root.appending(path: "photo.jpg")
            let sidecar = root.appending(path: "photo.xmp")
            DirectoryListingCache.shared.setContents([file, sidecar], for: root)
            let item = MediaItem(
                id: file.path, baseName: "photo", directoryURL: root, relativeDirectoryPath: "",
                kind: .photo, primaryFile: MediaFile(url: file, formatKind: .raster),
                mediaPair: nil, sidecarURL: sidecar
            )
            try await exercise(scenario, fixture: fixture, item: item, store: store)
        } catch {
            try await fixture.close()
            throw error
        }
        try await fixture.close()
    }

    private func open(_ item: MediaItem, store: URL) async -> MetadataSyncEngine {
        let engine = MetadataSyncEngine(storeDirectoryURL: store)
        engine.setStorageVolumeProfile(.networkShare)
        engine.isSyncSuspended = true
        engine.initializeMetadata(for: [item])
        await engine.waitForBackgroundHydration()
        await engine.waitForPendingStoreWrites()
        return engine
    }

    private func exercise(_ scenario: Scenario, fixture: SMBFixture, item: MediaItem, store: URL) async throws {
        var engine = await open(item, store: store)
        defer { engine.cancelTasks() }
        try #require(engine.syncState(for: item) == .synced)
        try #require(engine.curationMetadata(for: item) == CurationMetadata(starRating: 1))
        let local = CurationMetadata(starRating: scenario == .conflictAndReview ? 5 : 1, pickFlag: .picked)
        engine.stagePendingMetadata(local, for: item)
        await engine.waitForPendingStoreWrites()
        var expected = CurationMetadata(starRating: 4, pickFlag: .picked)
        var exposure = "+0.40"

        let remote = scenario == .deletion ? nil : try await fixture.bytes("rating")
        switch scenario {
        case .deletion:
            try await fixture.request("delete")
            expected = local
            await engine.flushPendingWrites()
        case .merge:
            await engine.flushPendingWrites()
        case .conflictAndReview:
            await engine.flushPendingWrites()
            try #require(engine.syncState(for: item) == .conflicted)
            let conflict = try #require(engine.conflict(for: item))
            #expect(conflict.starRatingDiff.isConflicted)
            #expect(conflict.local == local)
            #expect(conflict.remote.starRating == 4)
            #expect(try await fixture.bytes() == remote)
            let latest = try await fixture.bytes("latest")
            try await engine.resolveConflict(for: item, strategy: .useLocal)
            try #require(engine.syncState(for: item) == .conflicted)
            let refreshed = try #require(engine.conflict(for: item))
            #expect(refreshed.remote == CurationMetadata(starRating: 3, colorLabel: .green))
            #expect(await MetadataSyncStore(storeDirectoryURL: store).record(for: item.id)?.conflict == refreshed)
            #expect(try await fixture.bytes() == latest)
            try await engine.resolveConflict(for: item, strategy: .useLocal)
            expected = CurationMetadata(starRating: 5, pickFlag: .picked, colorLabel: .green)
            exposure = "+0.30"
        case .editDuringWrite:
            try await fixture.request("pause")
            let writingEngine = engine
            async let flush: Void = writingEngine.flushPendingWrites()
            try await fixture.request("observed")
            #expect(engine.syncState(for: item) == .loading)
            var next = local
            next.colorLabel = .green
            engine.stagePendingMetadata(next, for: item)
            try await fixture.request("release")
            await flush
            expected.colorLabel = .green
        case .journalRecovery:
            let pending = try #require(await MetadataSyncStore(storeDirectoryURL: store).record(for: item.id))
            #expect(pending.syncState == .pendingWrite)
            #expect(pending.metadata == local)
            engine.cancelTasks()
            engine = await open(item, store: store)
            #expect(engine.curationMetadata(for: item).pickFlag == .picked)
            await engine.flushPendingWrites()
        case .disconnect:
            try await fixture.request("disconnect")
            await engine.flushPendingWrites()
            try await fixture.request("observed")
            // macOS may transparently reconnect. An error must keep the edit recoverable.
            if engine.syncState(for: item) == .syncError {
                // The interrupted replacement must leave the previous file intact.
                #expect(try await fixture.bytes() == remote)
                let pending = try #require(await MetadataSyncStore(storeDirectoryURL: store).record(for: item.id))
                #expect(pending.syncState == .syncError)
                #expect(pending.metadata == local)
                try await fixture.request("reconnect")
                engine.cancelTasks()
                engine = await open(item, store: store)
                await engine.retryFailedWrites()
            }
        }

        await engine.waitForPendingStoreWrites()
        let bytes = try await fixture.bytes()
        #expect(try SidecarCodec.parse(data: bytes).curation == expected)
        if scenario != .deletion {
            #expect(String(decoding: bytes, as: UTF8.self).contains("crs:Exposure2012=\"\(exposure)\""))
        }
        #expect(engine.syncState(for: item) == .synced)
        #expect(engine.curationMetadata(for: item) == expected)
        #expect(engine.conflict(for: item) == nil)
        let record = try #require(await MetadataSyncStore(storeDirectoryURL: store).record(for: item.id))
        #expect(record.syncState == .synced)
        #expect(record.metadata == expected)
        #expect(record.conflict == nil)
        #expect(record.baseSnapshot?.fileDigest == SidecarCodec.computeDigest(for: bytes))
    }
}
