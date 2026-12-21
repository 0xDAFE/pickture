import CoreGraphics
import Foundation
import SwiftUI

struct MediaGridCellView: View, Equatable {
    let item: MediaItem
    let curation: CurationMetadata
    let syncState: SyncState
    let isSelected: Bool
    var style: LibraryGridStyle = .details
    var isRecursiveMode: Bool = false
    var previewSource: PreviewSource = .preferRaster
    var cacheGeneration: Int = 0
    var aspectRatio: CGFloat? = nil
    var metadataDeckHeight: CGFloat = CullingLayoutCalculator.defaultGridMetadataDeckHeight
    var needsHydration: Bool? = nil
    var onSelect: (() -> Void)? = nil
    var onDoubleClick: (() -> Void)? = nil
    var onResolveConflict: (() -> Void)? = nil
    var onCurationAction: ((CurationAction) -> Void)? = nil
    var cachedThumbnailProvider: (() -> CGImage?)? = nil
    var loadThumbnail: (() async -> CGImage?)? = nil
    var onThumbnailLoaded: ((CGImage) -> Void)? = nil
    var hydrateMetadata: (() async -> Void)? = nil

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var scaledDeckReference: CGFloat = 48.0

    var thumbnailTaskKey: String {
        "\(item.id)-\(previewSource.rawValue)-\(cacheGeneration)"
    }

    private var shouldHydrate: Bool {
        needsHydration ?? (syncState == .loading)
    }

    private var effectiveMetadataDeckHeight: CGFloat {
        let scale = scaledDeckReference / 48.0
        return metadataDeckHeight * scale
    }

    private var hoverPlateFill: Color {
        #if canImport(AppKit)
        Color(nsColor: .quaternarySystemFill).opacity(0.4)
        #else
        Color.secondary.opacity(0.4)
        #endif
    }

    private var nextColorLabel: ColorLabel {
        let all = ColorLabel.allCases
        guard let idx = all.firstIndex(of: curation.colorLabel) else {
            return .red
        }
        return all[(idx + 1) % all.count]
    }

    var body: some View {
        cellContent
            .onHover { hovering in
                if reduceMotion {
                    isHovered = hovering
                } else {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isHovered = hovering
                    }
                }
            }
            #if os(macOS)
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    onDoubleClick?()
                }
            )
            #endif
            .contextMenu {
                contextMenuContent
            }
            .modifier(
                MediaGridCellAccessibilityModifier(
                    summary: item.accessibilitySummary(curation: curation, syncState: syncState),
                    isSelected: isSelected,
                    isConflicted: syncState == .conflicted,
                    nextColorLabel: nextColorLabel,
                    onPrimaryAction: handlePrimarySelection,
                    onSelect: onSelect,
                    onDoubleClick: onDoubleClick,
                    onResolveConflict: onResolveConflict,
                    onCurationAction: onCurationAction
                )
            )
            .task(id: shouldHydrate) {
                if shouldHydrate {
                    await hydrateMetadata?()
                }
            }
    }

    private func handlePrimarySelection() {
        if syncState == .conflicted {
            onResolveConflict?()
        } else {
            #if os(iOS)
            onDoubleClick?()
            #else
            onSelect?()
            #endif
        }
    }

    private var imageButton: some View {
        Button(action: handlePrimarySelection) {
            VStack(spacing: 6) {
                GridImageStage(
                    item: item,
                    syncState: syncState,
                    isSelected: isSelected,
                    curation: curation,
                    style: style,
                    aspectRatio: aspectRatio,
                    thumbnailTaskKey: thumbnailTaskKey,
                    cachedThumbnailProvider: cachedThumbnailProvider,
                    loadThumbnail: loadThumbnail,
                    onThumbnailLoaded: onThumbnailLoaded
                )

                if style == .details {
                    filenameRowView
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var cellContent: some View {
        if style == .details {
            detailedCell
        } else {
            imageButton
        }
    }

    private var detailedCell: some View {
        VStack(alignment: .leading, spacing: 4) {
            imageButton
                #if os(iOS)
                .padding([.top, .horizontal], 6)
                #endif

            curationToolbarView
                #if os(macOS)
                .padding(.horizontal, 2)
                .frame(minHeight: max(28, effectiveMetadataDeckHeight - 20), alignment: .top)
                #endif
        }
        #if os(macOS)
        .padding(6)
        #endif
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(
                    isSelected
                        ? Color.accentColor.opacity(0.12)
                        : (isHovered ? hoverPlateFill : Color.clear)
                )
        )
        .contentShape(Rectangle())
    }
}

// Keep thumbnail loading and eviction local to the image stage. Each change
// otherwise rebuilds the cell's buttons, menus, and accessibility actions.
private struct GridImageStage: View {
    let item: MediaItem
    let syncState: SyncState
    let isSelected: Bool
    let curation: CurationMetadata
    let style: LibraryGridStyle
    let aspectRatio: CGFloat?
    let thumbnailTaskKey: String
    let cachedThumbnailProvider: (() -> CGImage?)?
    let loadThumbnail: (() async -> CGImage?)?
    let onThumbnailLoaded: ((CGImage) -> Void)?

    @Environment(\.decodedImageCache) private var imageCache
    @State private var thumbnailImage: DecodedImageCache.DisplayImage?
    @State private var isLoadingThumbnail = false
    @State private var memoryPurgeGeneration = 0
    @State private var isCellVisible = false
    @Environment(\.colorScheme) private var colorScheme

    private var thumbnailLoadTaskID: String {
        "\(thumbnailTaskKey)-\(memoryPurgeGeneration)"
    }

    private var currentAspectRatio: CGFloat {
        CullingLayoutCalculator.resolveAspectRatio(
            aspectRatio: aspectRatio,
            displayedThumbnail: thumbnailImage?.image,
            mediaKind: item.kind
        )
    }

    private var floatingDropShadowColor: Color {
        Color.black.opacity(colorScheme == .dark ? 0.22 : 0.12)
    }

    private var neutralPlaceholderFill: Color {
        #if canImport(AppKit)
        Color(nsColor: .quaternarySystemFill).opacity(0.5)
        #else
        Color.secondary.opacity(0.5)
        #endif
    }

    var body: some View {
        imageStageView
            .task(id: thumbnailLoadTaskID) {
                await runThumbnailLoadTask()
            }
            .onAppear { isCellVisible = true }
            .onDisappear {
                isCellVisible = false
                thumbnailImage = nil
            }
            .modifier(
                TransientImageLifecycleModifier(
                    isVisible: isCellVisible,
                    isLoading: isLoadingThumbnail,
                    hasImage: thumbnailImage != nil,
                    onClear: { thumbnailImage = nil },
                    onReload: { memoryPurgeGeneration &+= 1 }
                )
            )
    }

    private func runThumbnailLoadTask() async {
        if let cached = cachedThumbnailProvider?() {
            thumbnailImage = imageCache.holdForDisplay(cached)
            if aspectRatio == nil {
                onThumbnailLoaded?(cached)
            }
            return
        }
        thumbnailImage = nil
        guard let loadThumbnail else { return }
        isLoadingThumbnail = true
        defer { isLoadingThumbnail = false }
        guard let decoded = await loadThumbnail(), !Task.isCancelled else { return }
        thumbnailImage = imageCache.holdForDisplay(decoded)
        onThumbnailLoaded?(decoded)
    }

    // MARK: - Tier 1: Image Stage

    private var imageStageView: some View {
        GeometryReader { proxy in
            if isCellVisible {
                if style == .details {
                    silhouette(in: proxy.size)
                } else {
                    thumbnailTile(in: proxy.size)
                }
            }
        }
        .aspectRatio(style == .details ? 4.0 / 3.0 : 1, contentMode: .fit)
    }

    private func thumbnailTile(in size: CGSize) -> some View {
        let fit = style == .aspectRatio
        let bounds = fit ? CullingLayoutCalculator.gridItemSilhouetteSize(
            aspectRatio: currentAspectRatio, stageWidth: size.width, stageHeight: size.height
        ) : size
        return Rectangle()
            .fill(.quaternary)
            .frame(width: bounds.width, height: bounds.height)
            .overlay {
                if let image = thumbnailImage?.image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: fit ? .fit : .fill)
                } else if isLoadingThumbnail {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: item.kind == .video ? "video" : "photo")
                        .foregroundStyle(.secondary)
                }
            }
            .clipped()
            .overlay {
                ThumbnailBadges(item: item, curation: curation, syncState: syncState, size: bounds)
            }
            .overlay {
                if isSelected {
                    Rectangle().strokeBorder(.white, lineWidth: 4)
                    Rectangle().strokeBorder(.tint, lineWidth: 2.5)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
    }

    private func silhouette(in size: CGSize) -> some View {
        let silhouetteSize = CullingLayoutCalculator.gridItemSilhouetteSize(
            aspectRatio: currentAspectRatio,
            stageWidth: size.width,
            stageHeight: size.height,
            mediaKind: item.kind
        )
        return floatingSilhouetteView(size: silhouetteSize)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    @ViewBuilder
    private func floatingSilhouetteView(size: CGSize) -> some View {
        ZStack {
            if let cgImage = thumbnailImage?.image {
                Image(decorative: cgImage, scale: 1.0, orientation: .up)
                    .resizable()
                    .scaledToFit()
            } else {
                placeholderView
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 2.5)
        )
        .overlay(alignment: .topLeading) {
            formatBadgeView
                .padding(6)
        }
        .overlay(alignment: .topTrailing) {
            syncStateBadgeView
                .padding(6)
        }
        .overlay(alignment: .bottomTrailing) {
            if item.kind == .video {
                videoBadgeView
                    .padding(6)
            }
        }
        .shadow(
            color: floatingDropShadowColor,
            radius: 4,
            x: 0,
            y: 2
        )
    }

    @ViewBuilder
    private var placeholderView: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(neutralPlaceholderFill)
            .overlay(
                VStack(spacing: 6) {
                    if isLoadingThumbnail {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: item.kind == .video ? "film" : "photo")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                    }
                    Text(item.primaryFile.fileExtension.uppercased())
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            )
    }

    @ViewBuilder
    private var formatBadgeView: some View {
        if item.isMediaPair {
            Text(item.badgeText)
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.black.opacity(0.75), in: Capsule())
                .foregroundStyle(.yellow)
        } else {
            Text(item.primaryFile.fileExtension.uppercased())
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.black.opacity(0.65), in: Capsule())
                .foregroundStyle(.white)
        }
    }

    @ViewBuilder
    private var videoBadgeView: some View {
        Image(systemName: "play.fill")
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(.black.opacity(0.7), in: Capsule())
            .foregroundStyle(.white)
    }

    @ViewBuilder
    private var syncStateBadgeView: some View {
        switch syncState {
        case .conflicted:
            Label("Conflict", systemImage: "exclamationmark.triangle.fill")
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.orange, in: Capsule())
                .foregroundStyle(.white)
                .help("Resolve metadata conflict")

        case .pendingWrite:
            Label("Pending", systemImage: "arrow.triangle.2.circlepath")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.black.opacity(0.75), in: Capsule())
                .foregroundStyle(.orange)

        case .loading:
            ProgressView()
                .controlSize(.mini)
                .padding(4)
                .background(.black.opacity(0.65), in: Circle())

        case .syncError:
            Label("Sync Error", systemImage: "exclamationmark.circle.fill")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.red, in: Capsule())
                .foregroundStyle(.white)

        case .synced:
            EmptyView()
        }
    }
}

extension MediaGridCellView {
    // MARK: - Tier 2: Filename Row & Metadata Deck

    private var filenameRowView: some View {
        HStack(spacing: 4) {
            Text(item.baseName)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)

            if isRecursiveMode && !item.relativeDirectoryPath.isEmpty {
                Text("• \(item.relativeDirectoryPath)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.horizontal, 2)
    }

    private var curationToolbarView: some View {
        #if os(iOS)
        let gap: CGFloat = 0
        let iconFont: Font = .subheadline.weight(.medium)
        #else
        let gap: CGFloat = 4
        let iconFont: Font = .caption.weight(.medium)
        #endif
        return HStack(spacing: gap) {
            Button {
                let next: PickFlag = (curation.pickFlag == .picked) ? .unflagged : .picked
                onCurationAction?(.pickFlag(next))
            } label: {
                Image(systemName: curation.pickFlag == .picked ? "flag.fill" : "flag")
                    .font(iconFont)
                    .foregroundStyle(curation.pickFlag == .picked ? .green : .secondary)
                    #if !os(macOS)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.plain)
            .help("Flag as Picked")

            Button {
                let next: PickFlag = (curation.pickFlag == .rejected) ? .unflagged : .rejected
                onCurationAction?(.pickFlag(next))
            } label: {
                Image(systemName: curation.pickFlag == .rejected ? "xmark.circle.fill" : "xmark.circle")
                    .font(iconFont)
                    .foregroundStyle(curation.pickFlag == .rejected ? .red : .secondary)
                    #if !os(macOS)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.plain)
            .help("Mark as Rejected")

            Spacer(minLength: 0)

            // Star Ratings
            #if os(macOS)
            inlineStarButtons(hitTargetMinHeight: nil)
            #else
            ViewThatFits(in: .horizontal) {
                inlineStarButtons(hitTargetMinHeight: 44)
                compactTouchStarMenu
            }
            #endif

            Spacer(minLength: 0)

            // Color label menu
            colorLabelMenu
        }
        .padding(.top, 2)
    }

    private func inlineStarButtons(hitTargetMinHeight: CGFloat?) -> some View {
        HStack(spacing: hitTargetMinHeight == nil ? 1 : 0) {
            ForEach(1...5, id: \.self) { star in
                Button {
                    let newRating: StarRating = (curation.starRating.value == star) ? StarRating(0) : StarRating(star)
                    onCurationAction?(.starRating(newRating))
                } label: {
                    Image(systemName: star <= curation.starRating.value ? "star.fill" : "star")
                        .font(.caption2)
                        .foregroundStyle(star <= curation.starRating.value ? .yellow : .secondary.opacity(0.5))
                        .frame(minWidth: hitTargetMinHeight, minHeight: hitTargetMinHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var compactTouchStarMenu: some View {
        Menu {
            Button("0 Stars (Unrated)") { onCurationAction?(.starRating(0)) }
            ForEach(1...5, id: \.self) { rating in
                Button {
                    onCurationAction?(.starRating(StarRating(rating)))
                } label: {
                    HStack {
                        Text("\(rating) Star\(rating == 1 ? "" : "s")")
                        if curation.starRating.value == rating {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: curation.starRating.value > 0 ? "star.fill" : "star")
                    .font(.caption2)
                    .foregroundStyle(curation.starRating.value > 0 ? .yellow : .secondary)
                if curation.starRating.value > 0 {
                    Text("\(curation.starRating.value)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.primary)
                }
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Star Rating")
        .accessibilityValue("\(curation.starRating.value) stars")
        .help("Set Star Rating")
    }

    private var colorLabelMenu: some View {
        Menu {
            ForEach(ColorLabel.allCases, id: \.self) { label in
                Button {
                    onCurationAction?(.colorLabel(label))
                } label: {
                    HStack {
                        if label == .none {
                            Image(systemName: "tag")
                        } else {
                            Circle()
                                .fill(label.displayColor)
                                .frame(width: 8, height: 8)
                        }
                        Text(label.displayName)
                        if curation.colorLabel == label {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            colorLabelIndicator
                #if !os(macOS)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                #endif
        }
        #if os(macOS)
        .buttonStyle(.plain)
        #endif
        .help("Assign Color Label")
    }

    private var colorLabelIndicator: some View {
        ColorLabelIndicatorView(label: curation.colorLabel, diameter: 10, showEmptyAsTagIcon: true, strokeColor: .primary.opacity(0.25))
    }

    // MARK: - Context Menu

    @ViewBuilder
    private var contextMenuContent: some View {
        Button {
            onDoubleClick?()
        } label: {
            Label("Inspect in Filmstrip", systemImage: "rectangle.split.3x1")
        }

        #if os(iOS)
        Button("Select", systemImage: "checkmark.circle") { onSelect?() }
        #endif

        if syncState == .conflicted {
            Button {
                onResolveConflict?()
            } label: {
                Label("Resolve Conflict…", systemImage: "exclamationmark.triangle.fill")
            }
        }

        Divider()

        Menu("Star Rating") {
            Button("0 Stars (Unrated)") { onCurationAction?(.starRating(0)) }
            ForEach(1...5, id: \.self) { rating in
                Button("\(rating) Star\(rating == 1 ? "" : "s")") { onCurationAction?(.starRating(StarRating(rating))) }
            }
        }

        Menu("Pick Flag") {
            Button("Picked (P)") { onCurationAction?(.pickFlag(.picked)) }
            Button("Unflagged (U)") { onCurationAction?(.pickFlag(.unflagged)) }
            Button("Rejected (X)") { onCurationAction?(.pickFlag(.rejected)) }
        }

        Menu("Color Label") {
            ForEach(ColorLabel.allCases, id: \.self) { label in
                Button(label.displayName) { onCurationAction?(.colorLabel(label)) }
            }
        }
    }
}

private struct MediaGridCellAccessibilityModifier: ViewModifier {
    let summary: String
    let isSelected: Bool
    let isConflicted: Bool
    let nextColorLabel: ColorLabel
    let onPrimaryAction: (() -> Void)?
    let onSelect: (() -> Void)?
    let onDoubleClick: (() -> Void)?
    let onResolveConflict: (() -> Void)?
    let onCurationAction: ((CurationAction) -> Void)?

    private var actionHint: String {
        if isConflicted { return "Resolves metadata conflict" }
        #if os(iOS)
        return "Opens in Filmstrip. Use actions to rate or select."
        #else
        return "Selects item. Double-click or use actions to inspect in Filmstrip."
        #endif
    }

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(summary)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint(actionHint)
            .accessibilityAction {
                onPrimaryAction?()
            }
            #if os(iOS)
            .accessibilityAction(named: "Select") { onSelect?() }
            #endif
            .accessibilityAction(named: "Inspect in Filmstrip") {
                onDoubleClick?()
            }
            .modifier(MediaGridCellCurationActionsModifier(
                nextColorLabel: nextColorLabel,
                onCurationAction: onCurationAction
            ))
            .modifier(MediaGridCellStarActionsModifier(onCurationAction: onCurationAction))
            .modifier(ConflictAccessibilityActionModifier(isConflicted: isConflicted, onResolve: onResolveConflict))
    }
}

private struct MediaGridCellCurationActionsModifier: ViewModifier {
    let nextColorLabel: ColorLabel
    let onCurationAction: ((CurationAction) -> Void)?

    func body(content: Content) -> some View {
        content
            .accessibilityAction(named: "Flag as Picked") {
                onCurationAction?(.pickFlag(.picked))
            }
            .accessibilityAction(named: "Mark as Rejected") {
                onCurationAction?(.pickFlag(.rejected))
            }
            .accessibilityAction(named: "Unflag") {
                onCurationAction?(.pickFlag(.unflagged))
            }
            .accessibilityAction(named: "Set Color Label to \(nextColorLabel.displayName)") {
                onCurationAction?(.colorLabel(nextColorLabel))
            }
    }
}

private struct MediaGridCellStarActionsModifier: ViewModifier {
    let onCurationAction: ((CurationAction) -> Void)?

    func body(content: Content) -> some View {
        content
            .accessibilityAction(named: "Clear Star Rating") {
                onCurationAction?(.starRating(0))
            }
            .accessibilityAction(named: "Rate 1 Star") {
                onCurationAction?(.starRating(1))
            }
            .accessibilityAction(named: "Rate 2 Stars") {
                onCurationAction?(.starRating(2))
            }
            .accessibilityAction(named: "Rate 3 Stars") {
                onCurationAction?(.starRating(3))
            }
            .accessibilityAction(named: "Rate 4 Stars") {
                onCurationAction?(.starRating(4))
            }
            .accessibilityAction(named: "Rate 5 Stars") {
                onCurationAction?(.starRating(5))
            }
    }
}

private struct ConflictAccessibilityActionModifier: ViewModifier {
    let isConflicted: Bool
    let onResolve: (() -> Void)?

    func body(content: Content) -> some View {
        if isConflicted {
            content.accessibilityAction(named: "Resolve Conflict") {
                onResolve?()
            }
        } else {
            content
        }
    }
}

extension MediaGridCellView {
    static func == (lhs: MediaGridCellView, rhs: MediaGridCellView) -> Bool {
        lhs.item == rhs.item &&
        lhs.curation == rhs.curation &&
        lhs.syncState == rhs.syncState &&
        lhs.isSelected == rhs.isSelected &&
        lhs.style == rhs.style &&
        lhs.isRecursiveMode == rhs.isRecursiveMode &&
        lhs.previewSource == rhs.previewSource &&
        lhs.cacheGeneration == rhs.cacheGeneration &&
        lhs.aspectRatio == rhs.aspectRatio &&
        lhs.metadataDeckHeight == rhs.metadataDeckHeight &&
        lhs.needsHydration == rhs.needsHydration
    }
}
