import SwiftUI

struct PicktureToolbarContent: ToolbarContent {
    @Environment(\.horizontalSizeClass) private var envHorizontalSizeClass
    @Bindable var session: CullingSession
    @Binding var isFolderImporterPresented: Bool
    @Binding var isSettingsPresented: Bool
    var horizontalSizeClass: UserInterfaceSizeClass?
    var onReopenRecentFolder: (RecentFolder) -> Void

    init(
        session: CullingSession,
        horizontalSizeClass: UserInterfaceSizeClass? = nil,
        isFolderImporterPresented: Binding<Bool> = .constant(false),
        isSettingsPresented: Binding<Bool> = .constant(false),
        onReopenRecentFolder: @escaping (RecentFolder) -> Void = { _ in }
    ) {
        self.session = session
        self.horizontalSizeClass = horizontalSizeClass
        self._isFolderImporterPresented = isFolderImporterPresented
        self._isSettingsPresented = isSettingsPresented
        self.onReopenRecentFolder = onReopenRecentFolder
    }

    private var effectiveHorizontalSizeClass: UserInterfaceSizeClass? {
        horizontalSizeClass ?? envHorizontalSizeClass
    }

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if effectiveHorizontalSizeClass == .compact {
                if session.currentFolderURL != nil {
                    if session.viewMode == .filmstrip && (session.isSwipeModeEnabled || session.canUndoSwipe) {
                        undoSwipeButton
                    }
                    viewModePicker
                }
                if session.currentFolderURL != nil || session.syncSummaryState != .synced {
                    syncStateBadge
                }
                moreMenu
            } else {
                regularPrimaryToolbarItems
            }
        }

        if effectiveHorizontalSizeClass != .compact {
            #if os(macOS)
            ToolbarItem(placement: .secondaryAction) {
                workspaceMenu
            }
            #else
            ToolbarItemGroup(placement: .secondaryAction) {
                workspaceMenuItems
            }
            #endif
        }
    }

    // MARK: - Compact Menus

    @ViewBuilder
    private var moreMenu: some View {
        Menu("More", systemImage: "ellipsis.circle") {
            if session.currentFolderURL != nil {
                if session.viewMode == .filmstrip {
                    Menu {
                        Picker(
                            "Dock Position",
                            selection: Binding(
                                get: { session.filmstripDockPosition },
                                set: { session.setFilmstripDockPosition($0) }
                            )
                        ) {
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
    private var regularPrimaryToolbarItems: some View {
        if session.currentFolderURL != nil {
            viewModePicker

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

        if session.currentFolderURL != nil || session.syncSummaryState != .synced {
            syncStateBadge
        }
    }

    @ViewBuilder
    private var workspaceMenu: some View {
        Menu {
            workspaceMenuItems
        } label: {
            Label("Workspace", systemImage: "folder.badge.gearshape")
        }
        .help("Folder and workspace options")
    }

    @ViewBuilder
    private var workspaceMenuItems: some View {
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

            Picker("Filmstrip Dock Position", selection: $session.filmstripDockPosition) {
                ForEach(FilmstripDockPosition.allCases, id: \.self) { position in
                    Text(position == .bottom ? "Bottom Dock" : "Right Dock").tag(position)
                }
            }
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

struct SyncStateBadgeView: View {
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    let session: CullingSession
    var isCompact: Bool
    @State private var isErrorPopoverPresented: Bool = false

    var body: some View {
        let summaryState = session.syncSummaryState
        let helpText = syncBadgeHelpText
        let conflictsCount = session.conflictedItemsCount
        let syncErrorsCount = session.syncErrorItemsCount
        let pendingCount = session.pendingWritesCount

        Button {
            if conflictsCount > 0 {
                session.activeConflictItemID = nil
                session.isConflictSheetPresented = true
            } else if summaryState == .syncError {
                isErrorPopoverPresented = true
            } else if pendingCount > 0 {
                Task { await session.flushPendingWrites() }
            }
        } label: {
            HStack(spacing: 4) {
                switch summaryState {
                case .synced:
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case .pendingWrite:
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                case .loading:
                    ProgressView()
                        .controlSize(.mini)
                case .conflicted:
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                case .syncError:
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                }
                if !isCompact {
                    Text(session.syncSummaryBadgeText)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                } else if conflictsCount > 0 {
                    Text("\(conflictsCount)")
                        .font(.caption2.weight(.bold))
                        .lineLimit(1)
                } else if summaryState == .syncError {
                    if syncErrorsCount > 0 {
                        Text("\(syncErrorsCount)")
                            .font(.caption2.weight(.bold))
                            .lineLimit(1)
                    }
                } else if pendingCount > 0 {
                    Text("\(pendingCount)")
                        .font(.caption2.weight(.bold))
                        .lineLimit(1)
                }
            }
            .fixedSize()
            .padding(.horizontal, isCompact ? 8 : 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(badgeBackgroundColor(for: summaryState))
            )
            .overlay(
                Capsule()
                    .strokeBorder(badgeStrokeColor, lineWidth: differentiateWithoutColor ? 1.5 : 0)
            )
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            #endif
        }
        .buttonStyle(.plain)
        .accessibilityLabel(syncBadgeAccessibilityLabel)
        .accessibilityHint(syncBadgeAccessibilityHint)
        .help(helpText)
        .popover(isPresented: $isErrorPopoverPresented) {
            syncErrorPopover
        }
    }

    private func badgeBackgroundColor(for summaryState: SyncState) -> Color {
        switch summaryState {
        case .conflicted:
            return Color.orange.opacity(0.2)
        case .syncError:
            return Color.red.opacity(0.15)
        case .pendingWrite, .loading, .synced:
            return Color.secondary.opacity(0.12)
        }
    }

    private var badgeStrokeColor: Color {
        switch session.syncSummaryState {
        case .conflicted, .pendingWrite:
            return Color.orange
        case .syncError:
            return Color.red
        case .synced:
            return Color.green
        case .loading:
            return Color.secondary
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
            return "Flushes pending writes to disk"
        case .loading, .synced:
            return ""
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
            return "Pending Writes — \(verb) to flush pending writes"
        case .loading:
            return "Syncing…"
        case .synced:
            return "Sync Status — All changes saved"
        }
    }

    @ViewBuilder
    private var syncErrorPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                    isErrorPopoverPresented = false
                }
                .buttonStyle(.bordered)

                Button("Retry Now") {
                    isErrorPopoverPresented = false
                    Task {
                        await session.retryFailedWrites()
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(minWidth: 280, maxWidth: 360)
    }
}
