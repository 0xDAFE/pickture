import SwiftUI

struct GridContentView: View {
    let session: CullingSession
    var gridColumns: [GridItem]
    private let usesCustomGridColumns: Bool

    init(
        session: CullingSession,
        gridColumns: [GridItem]? = nil
    ) {
        self.session = session
        self.usesCustomGridColumns = gridColumns != nil
        self.gridColumns = gridColumns ?? [GridItem(.adaptive(minimum: 185, maximum: 260), spacing: 12)]
    }

    var body: some View {
        VStack(spacing: 0) {
            GridConflictBannerView(session: session)
            #if os(iOS)
            LibraryGrid(
                session: session,
                customColumns: usesCustomGridColumns ? gridColumns : nil
            )
            #else
            GridStatusSummaryBarView(session: session)
            Divider()
            GridItemsScrollView(
                session: session,
                gridColumns: gridColumns,
                usesCustomGridColumns: usesCustomGridColumns
            )
            #endif
        }
    }
}

private struct GridConflictBannerView: View {
    let session: CullingSession
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var shouldStackConflictBanner: Bool {
        horizontalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        VStack(spacing: 0) {
            if session.conflictedItemsCount > 0 {
                let layout = shouldStackConflictBanner
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                    : AnyLayout(HStackLayout(alignment: .center, spacing: 12))

                layout {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.headline)
                            .accessibilityHidden(true)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(session.conflictedItemsCount) Metadata Conflict\(session.conflictedItemsCount == 1 ? "" : "s") Detected")
                                .font(.subheadline.weight(.semibold))
                            Text("External edits on disk diverged from local changes. Review and resolve before syncing.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !shouldStackConflictBanner {
                        Spacer(minLength: 8)
                    }

                    Button("Resolve Conflicts…") {
                        session.activeConflictItemID = nil
                        session.isConflictSheetPresented = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    #if os(macOS)
                    .controlSize(.small)
                    #else
                    .controlSize(.regular)
                    #endif
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.15))

                Divider()
            }
        }
        .sensoryFeedback(.warning, trigger: session.conflictedItemsCount) { oldCount, newCount in
            newCount > oldCount
        }
    }
}

private struct GridStatusSummaryBarView: View {
    let session: CullingSession
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                statusSummaryItems
                Spacer(minLength: 0)
            }

            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    statusSummaryItems
                }
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, horizontalSizeClass == .compact ? 12 : 16)
        .padding(.vertical, verticalSizeClass == .compact ? 4 : 8)
        .background(.bar)
    }

    @ViewBuilder
    private var statusSummaryItems: some View {
        let itemWord = session.items.count == 1 ? "Item" : "Items"
        if session.filterCriteria.isActive {
            Label("\(session.visibleItems.count) of \(session.items.count) \(itemWord)", systemImage: "square.grid.3x3")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
        } else {
            Label("\(session.items.count) \(itemWord)", systemImage: "square.grid.3x3")
                .font(.caption.weight(.medium))
        }

        if session.visibleMediaPairCount > 0 {
            Text("• \(session.visibleMediaPairCount) RAW+JPEG Pair\(session.visibleMediaPairCount == 1 ? "" : "s")")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        if session.visibleVideoCount > 0 {
            Text("• \(session.visibleVideoCount) Video\(session.visibleVideoCount == 1 ? "" : "s")")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        if session.isDiscovering {
            HStack(spacing: 6) {
                Text("•")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                ProgressView()
                    .controlSize(.small)
                if let progress = session.openFolderProgress {
                    Text("Discovering… \(Int(progress * 100))%")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Discovering…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        }
    }
}

private struct GridItemsScrollView: View {
    let session: CullingSession
    let gridColumns: [GridItem]
    let usesCustomGridColumns: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var effectiveGridColumns: [GridItem] {
        if usesCustomGridColumns {
            return gridColumns
        }
        if horizontalSizeClass == .compact {
            return [GridItem(.adaptive(minimum: 155, maximum: 260), spacing: 10)]
        }
        return gridColumns
    }

    private var gridPaddingAndSpacing: CGFloat {
        horizontalSizeClass == .compact ? 10 : 12
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                MediaGrid(session: session, columns: effectiveGridColumns, spacing: gridPaddingAndSpacing)
                .padding(horizontalSizeClass == .compact ? 12 : 16)
            }
            .modifier(GridScrollActivityModifier(onScrollActivity: {
                session.notifyGridScrollingActivity()
            }))
            .background {
                GridScrollSyncView(session: session, proxy: proxy, reduceMotion: reduceMotion)
            }
        }
    }
}

struct MediaGrid: View {
    let session: CullingSession
    let columns: [GridItem]
    let spacing: CGFloat
    var style: LibraryGridStyle = .details
    var pinchLocation: CGPoint?
    var onPinchTarget: ((MediaItem.ID) -> Void)?

    var body: some View {
        LazyVGrid(columns: columns, spacing: spacing) {
            ForEach(session.visibleItems) { item in
                GridCellContainerView(item: item, session: session, style: style)
                    .background {
                        if let pinchLocation {
                            Color.clear.onGeometryChange(for: Bool.self) { tile in
                                tile.frame(in: .scrollView)
                                    .insetBy(dx: -spacing / 2, dy: -spacing / 2)
                                    .contains(pinchLocation)
                            } action: { containsPoint in
                                if containsPoint { onPinchTarget?(item.id) }
                            }
                        }
                    }
            }
        }
    }
}

struct GridCellContainerView: View {
    let item: MediaItem
    let session: CullingSession
    var style: LibraryGridStyle = .details

    @State private var curationFeedbackCounter = 0

    var body: some View {
        MediaGridCellView(
            item: item,
            curation: session.curationMetadata(for: item),
            syncState: session.syncState(for: item),
            isSelected: session.selectedItemID == item.id,
            style: style,
            isRecursiveMode: session.subfolderMode == .recursive,
            previewSource: session.thumbnailSource,
            cacheGeneration: session.cacheGeneration,
            aspectRatio: session.thumbnailAspectRatio(for: item),
            metadataDeckHeight: CullingLayoutCalculator.defaultGridMetadataDeckHeight,
            needsHydration: session.needsHydration(for: item),
            onSelect: {
                if session.selectedItemID != item.id {
                    curationFeedbackCounter &+= 1
                }
                session.selectedItemID = item.id
            },
            onDoubleClick: {
                session.isSearchFieldFocused = false
                session.selectedItemID = item.id
                session.setViewMode(.filmstrip)
            },
            onResolveConflict: {
                session.activeConflictItemID = item.id
                session.isConflictSheetPresented = true
            },
            onCurationAction: { action in
                session.applyCurationAction(action, to: item)
                curationFeedbackCounter &+= 1
            },
            cachedThumbnailProvider: { [session, item] in
                session.inMemoryThumbnailImage(for: item, maxPixelSize: 360)
            },
            loadThumbnail: { [session, item] in
                await session.loadThumbnailImage(for: item, maxPixelSize: 360)
            },
            onThumbnailLoaded: { [session, item] image in
                session.recordThumbnailAspectRatio(image.aspectRatio, for: item.id)
            },
            hydrateMetadata: { [session, item] in
                await session.hydrateMetadata(for: item)
            }
        )
        .equatable()
        .sensoryFeedback(.selection, trigger: curationFeedbackCounter)
    }
}

struct GridScrollSyncView: View {
    let session: CullingSession
    let proxy: ScrollViewProxy
    let reduceMotion: Bool
    var hasScrollPosition = false

    var body: some View {
        Color.clear
            .onChange(of: session.selectedItemID) { _, newID in
                if let newID, session.cullingSequence.index(for: newID) != nil {
                    scrollToItem(newID, using: proxy)
                }
            }
            .onChange(of: session.viewMode) { _, newMode in
                if newMode == .grid, let currentID = session.selectedItemID {
                    scrollToItem(currentID, anchor: .center, using: proxy)
                }
            }
            .onAppear {
                if !hasScrollPosition, let currentID = session.selectedItemID {
                    proxy.scrollTo(currentID, anchor: .center)
                }
            }
    }

    private func scrollToItem(_ id: String, anchor: UnitPoint? = nil, using proxy: ScrollViewProxy) {
        if reduceMotion || session.viewMode == .filmstrip {
            proxy.scrollTo(id, anchor: anchor)
        } else {
            withAnimation(.easeInOut(duration: 0.15)) {
                proxy.scrollTo(id, anchor: anchor)
            }
        }
    }
}

struct GridScrollActivityModifier: ViewModifier {
    let onScrollActivity: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onScrollPhaseChange { _, newPhase in
                if newPhase != .idle {
                    onScrollActivity()
                }
            }
        } else {
            content
        }
    }
}
