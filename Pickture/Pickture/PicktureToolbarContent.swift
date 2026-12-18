import SwiftUI

struct PicktureToolbarContent: ToolbarContent {
    @Environment(\.horizontalSizeClass) private var envHorizontalSizeClass
    @Bindable var session: CullingSession
    @Binding var isFolderImporterPresented: Bool
    @Binding var isSettingsPresented: Bool
    @Binding var isRatingToolsPresented: Bool
    @Binding var showFilmstripFilters: Bool
    var horizontalSizeClass: UserInterfaceSizeClass?
    var onReopenRecentFolder: (RecentFolder) -> Void

    init(
        session: CullingSession,
        horizontalSizeClass: UserInterfaceSizeClass? = nil,
        isFolderImporterPresented: Binding<Bool> = .constant(false),
        isSettingsPresented: Binding<Bool> = .constant(false),
        isRatingToolsPresented: Binding<Bool> = .constant(false),
        showFilmstripFilters: Binding<Bool> = .constant(false),
        onReopenRecentFolder: @escaping (RecentFolder) -> Void = { _ in }
    ) {
        self.session = session
        self.horizontalSizeClass = horizontalSizeClass
        self._isFolderImporterPresented = isFolderImporterPresented
        self._isSettingsPresented = isSettingsPresented
        self._isRatingToolsPresented = isRatingToolsPresented
        self._showFilmstripFilters = showFilmstripFilters
        self.onReopenRecentFolder = onReopenRecentFolder
    }

    private var effectiveHorizontalSizeClass: UserInterfaceSizeClass? {
        horizontalSizeClass ?? envHorizontalSizeClass
    }

    var body: some ToolbarContent {
        if session.currentFolderURL != nil {
            ToolbarTitleMenu {
                workspaceMenuItems
            }
        }

        if effectiveHorizontalSizeClass == .compact {
            if session.currentFolderURL != nil {
                if session.viewMode == .filmstrip && (session.isSwipeModeEnabled || session.canUndoSwipe) {
                    ToolbarItem(placement: .primaryAction) { undoSwipeButton }
                }
                modeSwitcher

                if #available(macOS 26, iOS 26, *) {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }
            }

            if session.currentFolderURL != nil || session.syncSummaryState != .synced {
                ToolbarItem(placement: .primaryAction) {
                    syncStateBadge
                }
                .highVisibilityPriorityIfAvailable()
            }

            ToolbarItem(placement: .primaryAction) {
                moreMenu
            }
        } else {
            if session.currentFolderURL != nil {
                modeSwitcher

                if #available(macOS 26, iOS 26, *) {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    if session.viewMode == .filmstrip {
                        filmstripControls
                    }

                    Button {
                        session.togglePreviewSource()
                    } label: {
                        Label(session.previewSource.shortLabel, systemImage: "photo.stack")
                    }
                    .help("Switch between Raster (JPEG/HEIC) and RAW preview (J)")
                }

                if #available(macOS 26, iOS 26, *) {
                    ToolbarSpacer(.fixed, placement: .primaryAction)
                }
            }

            if session.currentFolderURL != nil || session.syncSummaryState != .synced {
                ToolbarItem(placement: .primaryAction) {
                    syncStateBadge
                }
                .highVisibilityPriorityIfAvailable()
            }

            ToolbarItem(placement: .primaryAction) {
                regularMoreMenu
            }
        }
    }

    private var ratingToolsButton: some View {
        Button("Rating Tools", systemImage: "star") {
            isRatingToolsPresented = true
        }
    }

    // MARK: - Compact Menus

    @ViewBuilder
    private var moreMenu: some View {
        Menu("More", systemImage: "ellipsis") {
            filmstripDisplayActions
            if session.currentFolderURL != nil {
                if session.viewMode == .filmstrip {
                    ratingToolsButton

                    FilmstripDockPicker(session: session)

                    Button {
                        session.toggleBorderTapNavigation()
                    } label: {
                        Label(
                            session.isBorderTapNavigationEnabled ? "Edge Tap: On" : "Edge Tap: Off",
                            systemImage: session.isBorderTapNavigationEnabled ? "hand.tap.fill" : "hand.tap"
                        )
                    }

                    Button {
                        session.toggleSwipeMode()
                    } label: {
                        Label(
                            session.isSwipeModeEnabled ? "Swipe Culling: On" : "Swipe Culling: Off",
                            systemImage: session.isSwipeModeEnabled ? "hand.draw.fill" : "hand.draw"
                        )
                    }

                    Divider()
                }

                Button {
                    session.togglePreviewSource()
                } label: {
                    Label(
                        "Preview: \(session.previewSource.shortLabel)",
                        systemImage: "photo.stack"
                    )
                }

                autoAdvanceMenuButton

                if session.storageVolumeProfile == .networkShare {
                    Button {
                        session.toggleHighSpeedLANOverride()
                    } label: {
                        Label(
                            session.isHighSpeedLANOverrideEnabled ? "High-Speed LAN: On" : "High-Speed LAN: Off",
                            systemImage: session.isHighSpeedLANOverrideEnabled ? "bolt.horizontal.fill" : "network"
                        )
                    }
                }

                Divider()
            }

            Toggle(isOn: $session.isRecursiveSubfolderMode) {
                Label(
                    "Include Subfolders",
                    systemImage: session.isRecursiveSubfolderMode ? "folder.fill.badge.gearshape" : "folder"
                )
            }

            Button {
                refreshFolder()
            } label: {
                Label("Refresh Folder", systemImage: "arrow.clockwise")
            }
            .disabled(session.currentFolderURL == nil || session.isDiscovering)

            Button {
                isFolderImporterPresented = true
            } label: {
                Label("Open Folder…", systemImage: "folder.badge.plus")
            }

            #if !os(macOS)
            Divider()

            Button {
                isSettingsPresented = true
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
            #endif
        }
        .help("More session options")
    }

    @ToolbarContentBuilder
    private var modeSwitcher: some ToolbarContent {
        #if os(iOS)
        if #available(iOS 26, *) {
            ToolbarItem(placement: .primaryAction) { viewModePicker }
                .sharedBackgroundVisibility(.hidden)
                .highVisibilityPriorityIfAvailable()
        } else {
            ToolbarItem(placement: .primaryAction) { viewModePicker }
        }
        #else
        ToolbarItem(placement: .primaryAction) { viewModePicker }
            .highVisibilityPriorityIfAvailable()
        #endif
    }

    @ViewBuilder
    private var filmstripDisplayActions: some View {
        #if os(iOS)
        if session.viewMode == .filmstrip {
            if !session.filterCriteria.isActive {
                Button(showFilmstripFilters ? "Hide Filters" : "Show Filters", systemImage: "line.3.horizontal.decrease.circle") {
                    session.isSearchFieldFocused = false
                    showFilmstripFilters.toggle()
                }
            }
            if session.selectedItem?.kind == .photo {
                Button("Focus", systemImage: "arrow.up.left.and.arrow.down.right") {
                    session.isSearchFieldFocused = false
                    session.isPhotoFocusModeEnabled = true
                }
            }
        }
        #endif
    }

    // MARK: - Shared Controls

    @ViewBuilder
    private var viewModePicker: some View {
        Picker("View Mode", selection: $session.viewMode) {
            if effectiveHorizontalSizeClass == .compact {
                Label("Grid", systemImage: "square.grid.3x3")
                    .labelStyle(.iconOnly)
                    .tag(ViewMode.grid)
                Label("Filmstrip", systemImage: "rectangle.split.3x1")
                    .labelStyle(.iconOnly)
                    .tag(ViewMode.filmstrip)
            } else {
                Label("Grid", systemImage: "square.grid.3x3").tag(ViewMode.grid)
                Label("Filmstrip", systemImage: "rectangle.split.3x1").tag(ViewMode.filmstrip)
            }
        }
        .pickerStyle(.segmented)
        #if os(iOS)
        .frame(minWidth: 92)
        #endif
        .fixedSize()
        .help("Switch between Grid View (G) and Filmstrip View (E or Space)")
    }

    @ViewBuilder
    private var syncStateBadge: some View {
        SyncStateBadgeView(
            session: session,
            isCompact: effectiveHorizontalSizeClass == .compact
        )
    }

    @ViewBuilder
    private var undoSwipeButton: some View {
        Button {
            session.undoLastSwipe()
        } label: {
            Label("Undo", systemImage: "arrow.uturn.backward")
        }
        .disabled(!session.canUndoSwipe)
        .accessibilityLabel("Undo Last Swipe")
        .help("Undo Last Swipe (⌘Z)")
    }

    @ViewBuilder
    private var autoAdvanceLabel: some View {
        Label(
            session.isAutoAdvanceEnabled ? "Auto-Advance: On" : "Auto-Advance: Off",
            systemImage: session.isAutoAdvanceEnabled ? "forward.fill" : "forward"
        )
    }

    @ViewBuilder
    private var autoAdvanceMenuButton: some View {
        Button {
            session.toggleAutoAdvance()
        } label: {
            autoAdvanceLabel
        }
        .help("Toggle Auto-Advance after rating (A)")
    }

    @ViewBuilder
    private var autoAdvanceToolbarButton: some View {
        Button {
            session.toggleAutoAdvance()
        } label: {
            autoAdvanceLabel
                .foregroundStyle(session.isAutoAdvanceEnabled ? Color.accentColor : Color.primary)
        }
        .help("Toggle Auto-Advance after rating (A)")
    }

    // MARK: - Regular Toolbar Items

    @ViewBuilder
    private var regularMoreMenu: some View {
        Menu("More", systemImage: "ellipsis") {
            filmstripDisplayActions
            workspaceMenuItems
        }
        #if os(macOS)
        .menuIndicator(.hidden)
        #endif
        .help("Folder and workspace options")
    }

    @ViewBuilder
    private var workspaceMenuItems: some View {
        if session.viewMode == .filmstrip {
            ratingToolsButton
        }

        Button {
            isFolderImporterPresented = true
        } label: {
            Label("Open Folder…", systemImage: "folder.badge.plus")
        }

        Button {
            refreshFolder()
        } label: {
            Label("Refresh Folder", systemImage: "arrow.clockwise")
        }
        .disabled(session.currentFolderURL == nil || session.isDiscovering)
        .help("Refresh folder and re-check sidecars (⌘R)")

        Button {
            toggleSubfolderMode()
        } label: {
            Label(
                session.subfolderMode == .recursive ? "Include Subfolders: On" : "Include Subfolders: Off",
                systemImage: session.subfolderMode == .recursive
                    ? "folder.fill.badge.gearshape"
                    : "folder"
            )
        }
        .help("Include photos and videos in subfolders")

        Menu {
            if session.recentFolders.isEmpty {
                Text("No Recent Folders")
            } else {
                ForEach(session.recentFolders) { recent in
                    Button(recent.name) {
                        onReopenRecentFolder(recent)
                    }
                }
            }
        } label: {
            Label("Recent Folders", systemImage: "clock.arrow.circlepath")
        }

        if session.storageVolumeProfile == .networkShare {
            Button {
                session.toggleHighSpeedLANOverride()
            } label: {
                Label(
                    session.isHighSpeedLANOverrideEnabled ? "High-Speed LAN: On" : "High-Speed LAN: Off",
                    systemImage: session.isHighSpeedLANOverrideEnabled ? "bolt.horizontal.fill" : "network"
                )
            }
            #if os(iOS)
            .help(
                session.isHighSpeedLANOverrideEnabled
                    ? "High-Speed LAN mode active (4 concurrent workers)"
                    : "Network share throttled (2 concurrent workers). Tap to enable High-Speed LAN mode (4 workers)."
            )
            #else
            .help(
                session.isHighSpeedLANOverrideEnabled
                    ? "High-Speed LAN mode active (4 concurrent workers)"
                    : "Network share throttled (2 concurrent workers). Click to enable High-Speed LAN mode (4 workers)."
            )
            #endif
        }

        if session.currentFolderURL != nil && session.viewMode == .grid {
            Divider()

            autoAdvanceMenuButton
        }

        #if !os(macOS)
        if session.viewMode == .filmstrip {
            Divider()

            FilmstripDockPicker(session: session)
        }

        Divider()

        Button {
            isSettingsPresented = true
        } label: {
            Label("Settings", systemImage: "gearshape")
        }
        #endif
    }

    @ViewBuilder
    private var filmstripControls: some View {
        #if os(macOS)
        Menu {
            Picker("Dock Position", selection: $session.filmstripDockPosition) {
                ForEach(FilmstripDockPosition.allCases, id: \.self) { position in
                    Text(position == .bottom ? "Bottom Dock" : "Right Dock").tag(position)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Label(
                "Dock: \(session.filmstripDockPosition.displayName)",
                systemImage: session.filmstripDockPosition == .bottom ? "dock.rectangle" : "sidebar.right"
            )
        }
        .help("Filmstrip thumbnail strip dock position")
        #endif

        Button {
            session.toggleBorderTapNavigation()
        } label: {
            Label(
                session.isBorderTapNavigationEnabled ? "Edge Tap: On" : "Edge Tap: Off",
                systemImage: session.isBorderTapNavigationEnabled ? "hand.tap.fill" : "hand.tap"
            )
            .foregroundStyle(session.isBorderTapNavigationEnabled ? Color.accentColor : Color.secondary)
        }
        .help("Tap left or right edge to navigate")

        Button {
            session.toggleSwipeMode()
        } label: {
            Label(
                session.isSwipeModeEnabled ? "Swipe Culling: On" : "Swipe Culling: Off",
                systemImage: session.isSwipeModeEnabled ? "hand.draw.fill" : "hand.draw"
            )
            .foregroundStyle(session.isSwipeModeEnabled ? Color.accentColor : Color.primary)
        }
        .help("Swipe left or right to rate and advance")

        autoAdvanceToolbarButton

        if session.isSwipeModeEnabled || session.canUndoSwipe {
            undoSwipeButton
        }
    }

    private func refreshFolder() {
        Task {
            do {
                try await session.refreshFolder()
            } catch {
                session.lastErrorMessage = error.localizedDescription
            }
        }
    }

    private func toggleSubfolderMode() {
        Task {
            do {
                try await session.toggleSubfolderMode()
            } catch {
                session.lastErrorMessage = error.localizedDescription
            }
        }
    }
}

private extension ToolbarContent {
    @ToolbarContentBuilder
    func highVisibilityPriorityIfAvailable() -> some ToolbarContent {
        if #available(macOS 26.1, iOS 27, *) {
            self.visibilityPriority(.high)
        } else {
            self
        }
    }
}

struct SyncStateBadgeView: View {
    let session: CullingSession
    var isCompact: Bool = false
    @State private var isStatusPopoverPresented: Bool = false

    static func symbolName(for summaryState: SyncState) -> String {
        switch summaryState {
        case .synced:
            return "checkmark.circle"
        case .loading, .pendingWrite:
            return "arrow.triangle.2.circlepath"
        case .conflicted:
            return "exclamationmark.triangle.fill"
        case .syncError:
            return "exclamationmark.circle.fill"
        }
    }

    static func badgeCount(
        for summaryState: SyncState,
        conflictsCount: Int,
        syncErrorsCount: Int,
        pendingCount: Int
    ) -> Int {
        switch summaryState {
        case .conflicted:
            return conflictsCount
        case .syncError:
            return syncErrorsCount
        case .pendingWrite:
            return pendingCount
        case .loading, .synced:
            return 0
        }
    }

    var body: some View {
        let summaryState = session.syncSummaryState
        let helpText = syncBadgeHelpText
        let conflictsCount = session.conflictedItemsCount
        let syncErrorsCount = session.syncErrorItemsCount
        let pendingCount = session.pendingWritesCount
        let badgeCount = Self.badgeCount(
            for: summaryState,
            conflictsCount: conflictsCount,
            syncErrorsCount: syncErrorsCount,
            pendingCount: pendingCount
        )

        Button {
            if conflictsCount > 0 {
                session.activeConflictItemID = nil
                session.isConflictSheetPresented = true
            } else {
                isStatusPopoverPresented.toggle()
            }
        } label: {
            Label("Sync Status", systemImage: Self.symbolName(for: summaryState))
                .labelStyle(.iconOnly)
                .modifier(SyncIconStyleModifier(summaryState: summaryState))
        }
        .badge(badgeCount)
        .accessibilityLabel(syncBadgeAccessibilityLabel)
        .accessibilityHint(syncBadgeAccessibilityHint)
        .help(helpText)
        .popover(isPresented: $isStatusPopoverPresented) {
            syncStatusPopover
        }
    }

    private var syncBadgeAccessibilityLabel: String {
        switch session.syncSummaryState {
        case .conflicted:
            let count = session.conflictedItemsCount
            return "\(count) sync conflict\(count == 1 ? "" : "s")"
        case .syncError:
            let count = session.syncErrorItemsCount
            return count > 0
                ? "\(count) sync error\(count == 1 ? "" : "s")"
                : "Sync error"
        case .pendingWrite:
            let count = session.pendingWritesCount
            return "\(count) pending write\(count == 1 ? "" : "s")"
        case .loading:
            return "Syncing metadata"
        case .synced:
            return "All changes saved"
        }
    }

    private var syncBadgeAccessibilityHint: String {
        switch session.syncSummaryState {
        case .conflicted:
            return "Opens conflict resolution"
        case .syncError:
            return "Shows error details and retry option"
        case .pendingWrite:
            return "Shows pending writes and flush option"
        case .loading, .synced:
            return "Shows sync status details"
        }
    }

    private var syncBadgeHelpText: String {
        #if os(iOS)
        let verb = "Tap"
        #else
        let verb = "Click"
        #endif
        switch session.syncSummaryState {
        case .conflicted:
            return "Sync Conflicts — \(verb) to resolve conflicts"
        case .syncError:
            return "Sync Error — \(verb) for details and retry"
        case .pendingWrite:
            return "Pending Writes — \(verb) for details or to flush now"
        case .loading:
            return "Syncing Metadata…"
        case .synced:
            return "Synced — All changes saved"
        }
    }

    @ViewBuilder
    private var syncStatusPopover: some View {
        let summaryState = session.syncSummaryState
        let pendingCount = session.pendingWritesCount

        VStack(alignment: .leading, spacing: 12) {
            switch summaryState {
            case .synced:
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.title3)
                        .accessibilityHidden(true)
                    Text("All Changes Saved")
                        .font(.headline)
                }

                Text("All rating, flag, and color label changes are synced to XMP sidecars.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                HStack {
                    Spacer()
                    Button("Dismiss") {
                        isStatusPopoverPresented = false
                    }
                    .buttonStyle(.bordered)
                }

            case .loading:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Syncing Metadata…")
                        .font(.headline)
                }

                Text("Reading or writing XMP sidecars in the active workspace.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                HStack {
                    Spacer()
                    Button("Dismiss") {
                        isStatusPopoverPresented = false
                    }
                    .buttonStyle(.bordered)
                }

            case .pendingWrite:
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                        .font(.title3)
                        .accessibilityHidden(true)
                    Text("\(pendingCount) Pending Write\(pendingCount == 1 ? "" : "s")")
                        .font(.headline)
                }

                Text("Local curation edits are queued in the sync journal and will be written to XMP sidecars.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                HStack {
                    Spacer()
                    Button("Dismiss") {
                        isStatusPopoverPresented = false
                    }
                    .buttonStyle(.bordered)

                    Button("Flush Now") {
                        isStatusPopoverPresented = false
                        Task {
                            await session.flushPendingWrites()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }

            case .conflicted:
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.title3)
                        .accessibilityHidden(true)
                    Text("\(session.conflictedItemsCount) Sync Conflict\(session.conflictedItemsCount == 1 ? "" : "s")")
                        .font(.headline)
                }

                Text("External XMP sidecar edits conflict with local changes.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                HStack {
                    Spacer()
                    Button("Dismiss") {
                        isStatusPopoverPresented = false
                    }
                    .buttonStyle(.bordered)

                    Button("Resolve Conflicts…") {
                        isStatusPopoverPresented = false
                        session.activeConflictItemID = nil
                        session.isConflictSheetPresented = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                }

            case .syncError:
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                        .font(.title3)
                        .accessibilityHidden(true)
                    Text("Sync Error")
                        .font(.headline)
                }

                if let message = session.lastErrorMessage, !message.isEmpty {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                } else {
                    Text("Failed to write metadata changes to storage.")
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                }

                #if os(iOS)
                Text("If using a network share, disconnecting and reconnecting the server in the Files app may help restore write access.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                #else
                Text("If using a network share, disconnecting and reconnecting the server in Finder may help restore write access.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                #endif

                HStack {
                    Spacer()
                    Button("Dismiss") {
                        isStatusPopoverPresented = false
                    }
                    .buttonStyle(.bordered)

                    Button("Retry Now") {
                        isStatusPopoverPresented = false
                        Task {
                            await session.retryFailedWrites()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding()
        .frame(minWidth: 280, maxWidth: 360)
    }
}

private struct SyncIconStyleModifier: ViewModifier {
    let summaryState: SyncState

    func body(content: Content) -> some View {
        let styled = content
            .foregroundStyle(foregroundColor)

        if #available(macOS 15, iOS 18, *) {
            styled
                .symbolEffect(.rotate, isActive: summaryState == .loading)
        } else {
            styled
                .symbolEffect(.pulse, isActive: summaryState == .loading)
        }
    }

    private var foregroundColor: Color {
        switch summaryState {
        case .synced, .loading:
            return .primary
        case .pendingWrite, .conflicted:
            return .orange
        case .syncError:
            return .red
        }
    }
}
