import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import Pickture

@MainActor
struct ConflictResolutionSheetTests {

    private func makeDummyMediaItem(id: String, baseName: String) -> MediaItem {
        let dummyURL = URL(fileURLWithPath: "/dummy/\(baseName).jpg")
        let primaryFile = MediaFile(url: dummyURL, formatKind: .raster)
        return MediaItem(
            id: id,
            baseName: baseName,
            directoryURL: URL(fileURLWithPath: "/dummy"),
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: primaryFile,
            mediaPair: nil,
            sidecarURL: nil
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("PicktureConflictSheetTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    @Test("resolveActiveItem selects matching ID and falls back to first or nil cleanly")
    func resolveActiveItemSelectionAndFallback() {
        let item1 = makeDummyMediaItem(id: "item-1", baseName: "DSC_0001")
        let item2 = makeDummyMediaItem(id: "item-2", baseName: "DSC_0002")
        let item3 = makeDummyMediaItem(id: "item-3", baseName: "DSC_0003")
        let items = [item1, item2, item3]

        #expect(ConflictResolutionSheetView.resolveActiveItem(selectedItemID: "item-2", in: items)?.id == "item-2")
        #expect(ConflictResolutionSheetView.resolveActiveItem(selectedItemID: nil, in: items)?.id == "item-1")
        #expect(ConflictResolutionSheetView.resolveActiveItem(selectedItemID: "resolved-id", in: items)?.id == "item-1")
        #expect(ConflictResolutionSheetView.resolveActiveItem(selectedItemID: "item-2", in: []) == nil)
    }

    @Test("ConflictResolutionSheetView retains no CGImage or MediaItem arrays in stored state")
    func conflictResolutionSheetDoesNotRetainImagesOrItemArrays() {
        let session = CullingSession()
        let sheet = ConflictResolutionSheetView(session: session)

        let mirror = Mirror(reflecting: sheet)
        for child in mirror.children {
            let typeName = String(describing: type(of: child.value))
            #expect(!typeName.contains("CGImage"), "ConflictResolutionSheetView unexpectedly stores CGImage: \(typeName)")
            #expect(!typeName.contains("UIImage"), "ConflictResolutionSheetView unexpectedly stores UIImage: \(typeName)")
            #expect(!typeName.contains("NSImage"), "ConflictResolutionSheetView unexpectedly stores NSImage: \(typeName)")
            #expect(!typeName.contains("MediaItem"), "ConflictResolutionSheetView unexpectedly stores MediaItem: \(typeName)")
        }
    }

    @Test("ConflictResolutionSheetView active item resolution tracks CullingSession conflicts through resolution")
    func activeItemTracksSessionConflictsThroughResolution() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let baseMetadata = CurationMetadata(starRating: 1, pickFlag: .unflagged, colorLabel: .none)
        let baseXMP = try SidecarCodec.update(xmlData: nil, with: baseMetadata)

        for name in ["DSC_0001", "DSC_0002"] {
            try Data("jpg-data".utf8).write(to: root.appendingPathComponent("\(name).JPG"))
            try baseXMP.write(to: root.appendingPathComponent("\(name).xmp"))
        }

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot)
        session.isSyncSuspended = true
        try session.openFolder(at: root)
        await session.waitForBackgroundHydration()
        #expect(session.items.count == 2)

        for item in session.items {
            session.setStarRating(5, for: item)
        }

        let remoteMetadata = CurationMetadata(starRating: 3, pickFlag: .rejected, colorLabel: .red)
        let remoteXMP = try SidecarCodec.update(xmlData: baseXMP, with: remoteMetadata)
        for name in ["DSC_0001", "DSC_0002"] {
            try remoteXMP.write(to: root.appendingPathComponent("\(name).xmp"))
        }

        await session.flushPendingWrites()
        #expect(session.conflictedItemsCount == 2)

        let conflicted = session.conflictedItems
        #expect(conflicted.count == 2)
        let first = conflicted[0]
        let second = conflicted[1]

        session.activeConflictItemID = second.id
        let initialActive = ConflictResolutionSheetView.resolveActiveItem(
            selectedItemID: session.activeConflictItemID,
            in: conflicted
        )
        #expect(initialActive?.id == second.id)

        try await session.resolveConflict(for: second, strategy: .useLocal)
        let remaining = session.conflictedItems
        #expect(remaining.count == 1)
        let nextActive = ConflictResolutionSheetView.resolveActiveItem(
            selectedItemID: second.id,
            in: remaining
        )
        #expect(nextActive?.id == first.id)

        try await session.resolveConflict(for: first, strategy: .useRemote)
        #expect(session.conflictedItems.isEmpty)
        #expect(ConflictResolutionSheetView.resolveActiveItem(selectedItemID: first.id, in: session.conflictedItems) == nil)
    }
}
