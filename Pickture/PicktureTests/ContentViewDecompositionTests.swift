import Foundation
import SwiftUI
import Testing
@testable import Pickture

@MainActor
struct ContentViewDecompositionTests {

    @Test("SidebarContentView supports injected session and callback closures")
    func sidebarContentViewInitialization() {
        let session = CullingSession()
        var closedFolder = false
        var reopenedFolder: RecentFolder?

        let sidebar = SidebarContentView(
            session: session,
            onCloseFolder: { closedFolder = true },
            onReopenRecentFolder: { reopenedFolder = $0 }
        )
        #expect(sidebar.session === session)

        sidebar.onCloseFolder()
        #expect(closedFolder == true)

        let dummyRecent = RecentFolder(
            id: "test-id",
            name: "Shoot1",
            displayPath: "/path/Shoot1",
            bookmarkData: Data(),
            lastOpenedAt: Date()
        )
        sidebar.onReopenRecentFolder(dummyRecent)
        #expect(reopenedFolder == dummyRecent)
    }

    @Test("EmptyWorkspaceView supports initialization with recent folders list and injected session")
    func emptyWorkspaceViewInitialization() {
        let dummyRecent = RecentFolder(
            id: "rec-1",
            name: "Wedding",
            displayPath: "/photos/Wedding",
            bookmarkData: Data(),
            lastOpenedAt: Date()
        )
        var reopened: RecentFolder?

        let viewFromList = EmptyWorkspaceView(
            recentFolders: [dummyRecent],
            onReopenRecentFolder: { reopened = $0 }
        )
        #expect(viewFromList.recentFolders.count == 1)
        #expect(viewFromList.recentFolders.first?.name == "Wedding")

        viewFromList.onReopenRecentFolder(dummyRecent)
        #expect(reopened == dummyRecent)

        let session = CullingSession()
        let viewFromSession = EmptyWorkspaceView(session: session)
        #expect(viewFromSession.recentFolders == session.recentFolders)
    }

    @Test("GridContentView supports injected session and custom grid columns")
    func gridContentViewInitialization() {
        let session = CullingSession()
        let defaultGrid = GridContentView(session: session)
        #expect(defaultGrid.session === session)
        #expect(defaultGrid.gridColumns.count == 1)

        let customColumns = [GridItem(.fixed(200)), GridItem(.fixed(200))]
        let customGrid = GridContentView(session: session, gridColumns: customColumns)
        #expect(customGrid.gridColumns.count == 2)
    }

    @Test("PicktureToolbarContent conforms to ToolbarContent and supports injected parameters")
    func picktureToolbarContentInitialization() {
        let session = CullingSession()
        var reopened: RecentFolder?

        let toolbar = PicktureToolbarContent(
            session: session,
            horizontalSizeClass: .regular,
            onReopenRecentFolder: { reopened = $0 }
        )
        #expect(toolbar.session === session)
        #expect(toolbar.horizontalSizeClass == .regular)

        let dummyRecent = RecentFolder(
            id: "rec-2",
            name: "Portrait",
            displayPath: "/photos/Portrait",
            bookmarkData: Data(),
            lastOpenedAt: Date()
        )
        toolbar.onReopenRecentFolder(dummyRecent)
        #expect(reopened == dummyRecent)
    }

    @Test("ContentView instantiates subviews and binds session")
    func contentViewInitialization() {
        let session = CullingSession()
        let contentView = ContentView(session: session)
        #expect(contentView.session === session)
    }

    @Test("SyncStateBadgeView uses fixed native SF Symbols and exact badge counts across all sync states")
    func syncStateBadgeSymbolAndCountHelpers() {
        #expect(SyncStateBadgeView.symbolName(for: .synced) == "checkmark.circle")
        #expect(SyncStateBadgeView.symbolName(for: .loading) == "arrow.triangle.2.circlepath")
        #expect(SyncStateBadgeView.symbolName(for: .pendingWrite) == "arrow.triangle.2.circlepath")
        #expect(SyncStateBadgeView.symbolName(for: .conflicted) == "exclamationmark.triangle.fill")
        #expect(SyncStateBadgeView.symbolName(for: .syncError) == "exclamationmark.circle.fill")

        #expect(
            SyncStateBadgeView.badgeCount(
                for: .synced,
                conflictsCount: 2,
                syncErrorsCount: 3,
                pendingCount: 4
            ) == 0
        )
        #expect(
            SyncStateBadgeView.badgeCount(
                for: .loading,
                conflictsCount: 2,
                syncErrorsCount: 3,
                pendingCount: 4
            ) == 0
        )
        #expect(
            SyncStateBadgeView.badgeCount(
                for: .pendingWrite,
                conflictsCount: 0,
                syncErrorsCount: 0,
                pendingCount: 5
            ) == 5
        )
        #expect(
            SyncStateBadgeView.badgeCount(
                for: .conflicted,
                conflictsCount: 2,
                syncErrorsCount: 1,
                pendingCount: 3
            ) == 2
        )
        #expect(
            SyncStateBadgeView.badgeCount(
                for: .syncError,
                conflictsCount: 0,
                syncErrorsCount: 3,
                pendingCount: 4
            ) == 3
        )
    }

    @Test("ContentView navigationSubtitle reflects folder state, active filters, and sync status")
    func contentViewNavigationSubtitleFormatting() async throws {
        let emptySession = CullingSession()
        #expect(ContentView.navigationSubtitle(for: emptySession) == "")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PicktureSubtitleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("jpg-1".utf8).write(to: root.appendingPathComponent("IMG_0001.JPG"))
        try Data("jpg-2".utf8).write(to: root.appendingPathComponent("IMG_0002.JPG"))

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot)
        session.isSyncSuspended = true
        try session.openFolder(at: root)
        await session.waitForBackgroundHydration()

        #expect(ContentView.navigationSubtitle(for: session) == "2 Items • Synced")

        session.filterCriteria.searchQuery = "0001"
        #expect(ContentView.navigationSubtitle(for: session) == "1 of 2 Items • Synced")

        session.filterCriteria.searchQuery = ""
        if let first = session.items.first {
            session.setStarRating(4, for: first)
            await session.waitForPendingStoreWrites()
        }
        #expect(ContentView.navigationSubtitle(for: session) == "2 Items • 1 Pending")
    }
}
