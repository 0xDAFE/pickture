import SwiftUI

struct GridContentView: View {
    let session: CullingSession
    var gridColumns: [GridItem]

    init(
        session: CullingSession,
        gridColumns: [GridItem] = [GridItem(.adaptive(minimum: 185, maximum: 260), spacing: 12)]
    ) {
        self.session = session
        self.gridColumns = gridColumns
    }

    var body: some View {
        VStack(spacing: 0) {
            GridConflictBannerView(session: session)
            GridStatusSummaryBarView(session: session)
            Divider()
            GridItemsScrollView(session: session, gridColumns: gridColumns)
        }
    }
}

private struct GridConflictBannerView: View {
    let session: CullingSession

    var body: some View {
        if session.conflictedItemsCount > 0 {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.headline)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(session.conflictedItemsCount) Metadata Conflict\(session.conflictedItemsCount == 1 ? "" : "s") Detected")
                        .font(.subheadline.weight(.semibold))
                    Text("External edits on disk diverged from local changes. Review and resolve before syncing.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Resolve Conflicts…") {
                    session.activeConflictItemID = nil
                    session.isConflictSheetPresented = true
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.orange.opacity(0.15))

            Divider()
        }
    }
}

private struct GridStatusSummaryBarView: View {
    let session: CullingSession

    var body: some View {
        HStack(spacing: 12) {
            if session.filterCriteria.isActive {
                Label("\(session.visibleItems.count) of \(session.items.count) MediaItems", systemImage: "square.grid.3x3")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
            } else {
                Label("\(session.items.count) MediaItems", systemImage: "square.grid.3x3")
                    .font(.caption.weight(.medium))
            }

            if session.visibleMediaPairCount > 0 {
                Text("• \(session.visibleMediaPairCount) MediaPairs (RAW+JPG)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if session.visibleVideoCount > 0 {
                Text("• \(session.visibleVideoCount) Videos")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if session.isDiscovering {
                Text("•")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

private struct GridItemsScrollView: View {
    let session: CullingSession
    let gridColumns: [GridItem]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: gridColumns, spacing: 12) {
                    ForEach(session.visibleItems) { item in
                        MediaGridCellView(
                            item: item,
                            curation: session.curationMetadata(for: item),
                            syncState: session.syncState(for: item),
                            isSelected: session.selectedItemID == item.id,
                            isRecursiveMode: session.subfolderMode == .recursive,
                            previewSource: session.previewSource,
                            cacheGeneration: session.cacheGeneration,
                            cachedThumbnail: session.inMemoryThumbnailImage(for: item, maxPixelSize: 360),
                            aspectRatio: session.thumbnailAspectRatio(for: item),
                            metadataDeckHeight: CullingLayoutCalculator.defaultGridMetadataDeckHeight,
                            needsHydration: session.needsHydration(for: item),
                            onSelect: {
                                session.selectedItemID = item.id
                            },
                            onDoubleClick: {
                                session.selectedItemID = item.id
                                session.setViewMode(.filmstrip)
                            },
                            onResolveConflict: {
                                session.activeConflictItemID = item.id
                                session.isConflictSheetPresented = true
                            },
                            onCurationAction: { action in
                                session.applyCurationAction(action, to: item)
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
                        .id(item.id)
                    }
                }
                .padding(16)
            }
            .modifier(GridScrollActivityModifier(onScrollActivity: {
                session.notifyGridScrollingActivity()
            }))
            .onChange(of: session.selectedItemID) { _, newID in
                if let newID, session.viewMode == .grid {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        proxy.scrollTo(newID)
                    }
                }
            }
            .onChange(of: session.viewMode) { _, newMode in
                if newMode == .grid, let currentID = session.selectedItemID {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        proxy.scrollTo(currentID, anchor: .center)
                    }
                }
            }
            .onAppear {
                if let currentID = session.selectedItemID {
                    proxy.scrollTo(currentID, anchor: .center)
                }
            }
        }
    }
}

private struct GridScrollActivityModifier: ViewModifier {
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
