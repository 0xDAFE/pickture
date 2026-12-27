//
//  ContentView.swift
//  Pickture
//
//  Created by David on 27.09.26.
//

import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var libraryWidth: CGFloat = 0
    @Bindable var session: CullingSession
    let openFolderRequestID: Int
    let closeFolderRequestID: Int
    /// Intentional one-time state seed: on compact screens (iPhone / Slide Over), the app
    /// always launches anchored to the sidebar (.sidebar) per ADR 0004.
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .sidebar
    @State private var columnVisibility: NavigationSplitViewVisibility = .detailOnly
    #if os(iOS)
    @State private var visibilityBeforeFocus: NavigationSplitViewVisibility?
    #endif
    @State private var isFolderImporterPresented = false
    @State private var isRatingToolsPresented = false
    @State private var isSettingsPresented = false
    @State private var isCloseConfirmationPresented = false
    @State private var pendingWritesCountForClose = 0
    @State private var activeOpenTask: Task<Void, Never>?
    @FocusState private var workspaceFocus: ViewMode?

    init(
        session: CullingSession,
        openFolderRequestID: Int = 0,
        closeFolderRequestID: Int = 0
    ) {
        self.session = session
        self.openFolderRequestID = openFolderRequestID
        self.closeFolderRequestID = closeFolderRequestID
    }

    var body: some View {
        NavigationSplitView(
            columnVisibility: $columnVisibility,
            preferredCompactColumn: $preferredCompactColumn
        ) {
            // Split view sidebars can have compact traits on a full-width iPad.
            SidebarContentView(
                session: session,
                isCompactWorkspace: horizontalSizeClass == .compact,
                isFolderImporterPresented: $isFolderImporterPresented,
                isSettingsPresented: $isSettingsPresented,
                onReturnToWorkspace: showWorkspace,
                onCloseFolder: { handleCloseFolder(force: false) },
                onReopenRecentFolder: handleReopenRecentFolder
            )
        } detail: {
            detailContent
                .environment(\.decodedImageCache, session.imageCache)
                #if os(macOS)
                // Leave room for the preview and right-hand thumbnails when both side panels are open.
                .navigationSplitViewColumnWidth(min: 380, ideal: 860)
                #endif
        }
        #if os(macOS)
        // An inspector inside the canvas installs a second title bar over the photo.
        .modifier(MacMediaInspector(session: session))
        #else
        .modifier(WorkspaceStatusBar(hidden: session.isPhotoFocusModeEnabled))
        .onChange(of: session.isPhotoFocusModeEnabled) { _, focused in
            if focused {
                guard horizontalSizeClass == .regular, columnVisibility != .detailOnly else { return }
                visibilityBeforeFocus = columnVisibility
                columnVisibility = .detailOnly
            } else if let previous = visibilityBeforeFocus {
                visibilityBeforeFocus = nil
                if horizontalSizeClass == .regular, session.viewMode == .filmstrip, session.currentFolderURL != nil {
                    columnVisibility = previous
                }
            }
        }
        #endif
        #if DEBUG && targetEnvironment(simulator)
        .onAppear {
            guard let root = PicktureApp.testRoot, session.currentFolderURL == nil else { return }
            do {
                try session.openFolder(at: root.appending(path: "Photos"))
                showWorkspace()
            } catch {
                session.lastErrorMessage = error.localizedDescription
            }
        }
        #endif
        .fileImporter(
            isPresented: $isFolderImporterPresented,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let folderURL = urls.first else { return }
                activeOpenTask?.cancel()
                activeOpenTask = Task {
                    do {
                        try await session.openFolderAsync(at: folderURL, lazySidecars: true)
                        guard !Task.isCancelled else { return }
                        session.lastErrorMessage = nil
                        showWorkspace()
                    } catch {
                        guard !Task.isCancelled, !(error is CancellationError) else { return }
                        session.lastErrorMessage = error.localizedDescription
                    }
                }
            case .failure(let error):
                session.lastErrorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $isRatingToolsPresented) {
            NavigationStack {
                Form {
                    FilmstripRatingSection()
                }
                .formStyle(.grouped)
                .navigationTitle("Rating Tools")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { isRatingToolsPresented = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog(
            "Pending Writes in Progress",
            isPresented: $isCloseConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Close Anyway", role: .destructive) {
                handleCloseFolder(force: true)
            }
            Button("Keep Waiting", role: .cancel) {}
        } message: {
            Text("\(pendingWritesCountForClose) pending change\(pendingWritesCountForClose == 1 ? "" : "s") haven't finished saving to disk. Your ratings and flags are saved locally and will sync when you reopen this folder.")
        }
        #if !os(macOS)
        .sheet(isPresented: $isSettingsPresented) {
            SettingsSheetView(session: session)
        }
        .onChange(of: isSettingsPresented) { _, newValue in
            if !newValue && !session.isSearchFieldFocused {
                workspaceFocus = session.viewMode
            }
        }
        #endif
        .sheet(isPresented: $session.isConflictSheetPresented) {
            ConflictResolutionSheetView(session: session)
        }
        .onChange(of: openFolderRequestID) { _, _ in
            isFolderImporterPresented = true
        }
        .onChange(of: closeFolderRequestID) { _, _ in
            if session.currentFolderURL != nil {
                handleCloseFolder(force: false)
            }
        }
        .sensoryFeedback(.success, trigger: session.viewMode) { oldMode, newMode in
            oldMode == .filmstrip && newMode == .grid
        }
        .onChange(of: session.isConflictSheetPresented) { _, newValue in
            if !newValue && !session.isSearchFieldFocused {
                workspaceFocus = session.viewMode
            }
        }
        .onChange(of: isFolderImporterPresented) { _, newValue in
            if !newValue && !session.isSearchFieldFocused {
                workspaceFocus = session.viewMode
            }
        }
        .onChange(of: session.isSearchFieldFocused) { _, newValue in
            if !newValue {
                workspaceFocus = session.viewMode
            }
        }
        .onChange(of: session.currentFolderURL) { _, newURL in
            if newURL != nil && !session.isSearchFieldFocused {
                workspaceFocus = session.viewMode
            }
        }
        .onChange(of: session.viewMode) { _, mode in
            if mode == .grid && session.currentFolderURL != nil {
                showWorkspace()
            }
            if !session.isSearchFieldFocused {
                workspaceFocus = session.viewMode
            }
        }
    }

    private func showWorkspace() {
        preferredCompactColumn = .detail
        columnVisibility = .detailOnly
    }

    private func handleReopenRecentFolder(_ recent: RecentFolder) {
        activeOpenTask?.cancel()
        activeOpenTask = Task {
            do {
                try await session.reopenRecentFolderAsync(recent, lazySidecars: true)
                guard !Task.isCancelled else { return }
                session.lastErrorMessage = nil
                showWorkspace()
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                session.lastErrorMessage = error.localizedDescription
            }
        }
    }

    private func handleCloseFolder(force: Bool = false) {
        activeOpenTask?.cancel()
        activeOpenTask = nil
        Task {
            let result = await session.closeFolder(force: force)
            switch result {
            case .success, .closedWithPendingJournaled:
                preferredCompactColumn = .sidebar
            case .pendingWritesRemaining(let count):
                pendingWritesCountForClose = count
                isCloseConfirmationPresented = true
            }
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        #if os(iOS)
        NavigationStack(path: viewerPath) {
            workspace(.grid)
                .navigationDestination(for: ViewMode.self) { _ in
                    // A zoom navigation transition installs an interactive pinch-to-pop
                    // on the entire destination. Only the canvas should handle pinches.
                    workspace(.filmstrip)
                }
        }
        #else
        workspace(session.viewMode)
        #endif
    }

    // A native Back gesture and keyboard / culling commands share one mode.
    private var viewerPath: Binding<[ViewMode]> {
        Binding(
            get: {
                session.viewMode == .filmstrip && session.currentFolderURL != nil && !session.items.isEmpty
                    ? [.filmstrip] : []
            },
            set: { path in
                if path.isEmpty && session.viewMode == .filmstrip {
                    session.setViewMode(.grid)
                }
            }
        )
    }

    private func workspace(_ mode: ViewMode) -> some View {
        VStack(spacing: 0) {
            if columnVisibility == .detailOnly {
                WorkspaceErrorBanner(session: session)
            }

            if session.currentFolderURL == nil {
                #if os(iOS)
                FolderLandingView(
                    session: session,
                    showsRecents: columnVisibility == .detailOnly,
                    isFolderImporterPresented: $isFolderImporterPresented,
                    onReopenRecentFolder: handleReopenRecentFolder
                )
                #else
                EmptyWorkspaceView(
                    session: session,
                    isFolderImporterPresented: $isFolderImporterPresented,
                    onReopenRecentFolder: handleReopenRecentFolder
                )
                #endif
            } else if session.items.isEmpty {
                if session.isDiscovering {
                    DiscoveringFolderProgressView(session: session)
                } else {
                    emptyFolderView
                }
            } else {
                #if os(iOS)
                if mode == session.viewMode && !session.isPhotoFocusModeEnabled {
                    LibraryFilterStatus(session: session)
                }
                #else
                FilterCriteriaBarView(session: session)
                #endif

                if session.visibleItems.isEmpty {
                    noMatchingItemsView
                } else if mode == .grid {
                    GridContentView(session: session)
                } else {
                    FilmstripView(session: session)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            // Isolate focusable key-capture target in the background so .focusEffectDisabled()
            // does not strip focus rings from interactive controls for Full Keyboard Access users.
            Color.clear
                .focusable(mode == session.viewMode)
                .focused($workspaceFocus, equals: mode)
                .focusEffectDisabled()
        }
        .defaultFocus($workspaceFocus, mode)
        #if os(iOS)
        .onAppear {
            if mode == session.viewMode && !session.isSearchFieldFocused {
                workspaceFocus = mode
            }
        }
        #endif
        .onKeyPress(phases: .down) { press in
            // When search field is focused, do not intercept single-key curation shortcuts
            if session.isPhotoFocusModeEnabled && press.key == .escape {
                session.isPhotoFocusModeEnabled = false
                return .handled
            }
            if session.isSearchFieldFocused {
                if press.key == .escape {
                    session.filterCriteria.searchQuery = ""
                    session.isSearchFieldFocused = false
                    return .handled
                }
                return .ignored
            }

            #if os(iOS)
            if press.key == .escape && mode == .filmstrip {
                session.setViewMode(.grid)
                return .handled
            }
            #endif

            if press.modifiers == .command && press.characters.lowercased() == "z" {
                return session.undoLastSwipe() ? .handled : .ignored
            }
            if press.modifiers == .command && press.characters.lowercased() == "f" {
                if session.currentFolderURL != nil && !session.items.isEmpty {
                    session.isSearchFieldFocused = true
                    return .handled
                }
                return .ignored
            }

            guard press.modifiers.intersection([.command, .control, .option]).isEmpty else {
                return .ignored
            }

            if press.key == .return && session.viewMode == .grid && session.selectedItemID != nil {
                session.setViewMode(.filmstrip)
                return .handled
            }
            if session.handleShortcutKey(press.characters) {
                return .handled
            }
            if press.key == .space {
                if session.handleShortcutKey(" ") { return .handled }
            } else if press.key == .leftArrow {
                if session.handleShortcutKey("left") { return .handled }
            } else if press.key == .rightArrow {
                if session.handleShortcutKey("right") { return .handled }
            } else if press.key == .upArrow {
                if session.handleShortcutKey("up") { return .handled }
            } else if press.key == .downArrow {
                if session.handleShortcutKey("down") { return .handled }
            }
            return .ignored
        }
        #if os(iOS)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if mode == .grid { libraryWidth = width }
        }
        .navigationTitle(mode == .grid ? (session.currentFolderURL?.lastPathComponent ?? "") : "")
        .toolbarTitleDisplayMode(
            mode == .filmstrip || session.currentFolderURL == nil || session.isSearchFieldFocused
                || session.filterCriteria.isActive ? .inline : .inlineLarge
        )
        .modifier(ViewerChromeModifier(hidden: mode == .filmstrip && session.isPhotoFocusModeEnabled))
        .onChange(of: session.selectedItem?.kind) {
            if session.selectedItem?.kind != .photo { session.isPhotoFocusModeEnabled = false }
        }
        #else
        .navigationTitle(session.currentFolderURL?.lastPathComponent ?? "Pickture")
        #endif
        .modifier(AdaptiveNavigationSubtitleModifier(session: session, mode: mode))
        .toolbar {
            PicktureToolbarContent(
                session: session,
                horizontalSizeClass: horizontalSizeClass,
                isFolderImporterPresented: $isFolderImporterPresented,
                isSettingsPresented: $isSettingsPresented,
                isRatingToolsPresented: $isRatingToolsPresented,
                mode: mode,
                libraryWidth: libraryWidth,
                onReopenRecentFolder: handleReopenRecentFolder
            )
        }
    }

    private var emptyFolderView: some View {
        ContentUnavailableView {
            Label("No Photos or Videos Found", systemImage: "photo.on.rectangle.angled")
        } description: {
            Text(
                session.subfolderMode == .immediate
                    ? "No supported RAW, image, or video files in this folder. Try enabling Include Subfolders to scan subdirectories."
                    : "No supported RAW, image, or video files were found in this folder or its subdirectories."
            )
        } actions: {
            if session.subfolderMode == .immediate {
                Button("Include Subfolders") {
                    Task {
                        do {
                            try await session.setSubfolderMode(.recursive)
                        } catch {
                            session.lastErrorMessage = error.localizedDescription
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            Button("Open Another Folder…") {
                isFolderImporterPresented = true
            }
        }
    }

    private var noMatchingItemsView: some View {
        ContentUnavailableView {
            Label("No Matching Items", systemImage: "line.3.horizontal.decrease.circle")
        } description: {
            Text("No items match your active filter criteria. Try adjusting or resetting filters.")
        } actions: {
            Button("Reset Filters") {
                session.resetFilters()
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var navigationSubtitleText: String {
        Self.navigationSubtitle(for: session)
    }

    static func navigationSubtitle(for session: CullingSession, compact: Bool = false) -> String {
        guard session.currentFolderURL != nil else {
            return ""
        }
        if session.isDiscovering {
            if let progress = session.openFolderProgress {
                return "Discovering files… \(Int(progress * 100))%"
            }
            return "Discovering files…"
        }
        let itemWord = session.items.count == 1 ? "Item" : "Items"
        let counts = session.filterCriteria.isActive
            ? "\(session.visibleItems.count) of \(session.items.count)"
            : "\(session.items.count)"
        let itemPart = "\(counts) \(itemWord)"
        // The sync button already announces success. Keep warnings and pending work visible.
        if compact, session.syncSummaryState == .synced {
            return session.filterCriteria.isActive ? counts : itemPart
        }
        let syncPart = session.syncSummaryState == .loading
            ? "Syncing…"
            : session.syncSummaryBadgeText
        return "\(itemPart) • \(syncPart)"
    }
}

private struct DiscoveringFolderProgressView: View {
    let session: CullingSession

    var body: some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
            if let progress = session.openFolderProgress {
                Text("Discovering files… \(Int(progress * 100))%")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                Text("Discovering files…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            session.openFolderProgress.map { "Discovering files, \(Int($0 * 100)) percent" }
                ?? "Discovering files"
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#if os(iOS)
private struct WorkspaceStatusBar: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        // The split view owns the status bar, even when collapsed on iPhone.
        let visibility: Visibility = hidden ? .hidden : .automatic
        if #available(iOS 27, *) {
            content.toolbarVisibility(visibility, for: .statusBar)
                .persistentSystemOverlays(visibility)
        } else {
            content.statusBarHidden(hidden)
                .persistentSystemOverlays(visibility)
        }
    }
}

private struct ViewerChromeModifier: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        let visibility: Visibility = hidden ? .hidden : .automatic
        if #available(iOS 18, *) {
            content.toolbarVisibility(visibility, for: .navigationBar)
        } else {
            content.toolbar(visibility, for: .navigationBar)
        }
    }
}
#endif

private struct AdaptiveNavigationSubtitleModifier: ViewModifier {
    let session: CullingSession
    let mode: ViewMode
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func body(content: Content) -> some View {
        #if os(macOS)
        content.navigationSubtitle(ContentView.navigationSubtitle(for: session))
        #else
        if #available(iOS 26, *) {
            let subtitle = ContentView.navigationSubtitle(for: session, compact: dynamicTypeSize.isAccessibilitySize)
            content.navigationSubtitle(mode == .grid ? subtitle : "")
        } else {
            content
        }
        #endif
    }
}

#Preview("Grid View (Sample Shoot)") {
    ContentView(session: SelfContainedPreviewData.makeSampleSession())
        #if os(macOS)
        .frame(minWidth: 1180, minHeight: 680)
        #endif
}

@MainActor
private enum SelfContainedPreviewData {
    static func makeSampleSession() -> CullingSession {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PickturePreviewShoot", isDirectory: true)
        let day1 = root.appendingPathComponent("Day1_Ceremony", isDirectory: true)
        let day2 = root.appendingPathComponent("Day2_Portraits", isDirectory: true)
        try? FileManager.default.createDirectory(at: day1, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: day2, withIntermediateDirectories: true)

        writePreviewImage(to: day1.appendingPathComponent("DSC0101.JPG"), r: 64, g: 132, b: 214)
        try? Data("raw".utf8).write(to: day1.appendingPathComponent("DSC0101.ARW"))

        writePreviewImage(to: day1.appendingPathComponent("DSC0102.JPG"), r: 218, g: 124, b: 68)
        try? Data("raw".utf8).write(to: day1.appendingPathComponent("DSC0102.CR3"))

        writePreviewImage(to: day1.appendingPathComponent("DSC0103.PNG"), r: 72, g: 168, b: 118)
        try? Data("video".utf8).write(to: day1.appendingPathComponent("DSC0103.MOV"))

        writePreviewImage(to: day2.appendingPathComponent("IMG_2040.JPG"), r: 158, g: 96, b: 196)
        try? Data("raw".utf8).write(to: day2.appendingPathComponent("IMG_2040.NEF"))

        writePreviewImage(to: day2.appendingPathComponent("IMG_2041.JPG"), r: 214, g: 172, b: 64)

        let videoThumbURL = day1.appendingPathComponent(".video_preview.jpg")
        writePreviewImage(to: videoThumbURL, r: 58, g: 82, b: 124)
        let videoThumbData = try? Data(contentsOf: videoThumbURL)

        let storeURL = root.appendingPathComponent(".preview-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeURL, subfolderMode: .recursive)
        try? session.openFolder(at: root)
        for item in session.items {
            let key = session.thumbnailCacheKey(for: item, maxPixelSize: 360)
            if item.kind == .photo {
                let file = item.preferredFile(for: session.previewSource)
                if let extracted = PreviewLoader.extractImageThumbnail(from: file.url, maxPixelSize: 360) {
                    Task { await session.mediaCache.storeData(extracted.jpegData, forKey: key) }
                }
            } else if let videoThumbData {
                Task { await session.mediaCache.storeData(videoThumbData, forKey: key) }
            }
        }
        session.setUserConfiguredCacheSizeLimitBytes(session.cacheSizeLimitBytes)
        session.selectedItemID = session.items.first?.id
        return session
    }

    private static func writePreviewImage(to url: URL, r: UInt8, g: UInt8, b: UInt8) {
        if FileManager.default.fileExists(atPath: url.path) {
            return
        }
        let width = 80
        let height = 60
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let boost = UInt8((x + y) % 36)
                pixels[offset] = r &+ boost
                pixels[offset + 1] = g &+ boost
                pixels[offset + 2] = b &+ boost
                pixels[offset + 3] = 255
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            return
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        if CGImageDestinationFinalize(dest) {
            try? (mutableData as Data).write(to: url)
        }
    }
}
