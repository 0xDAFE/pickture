#if os(iOS)
import SwiftUI

/// Fixed intervals keep the item under the center stable as previews arrive.
struct FilmstripScrubber: View {
    let session: CullingSession
    let position: FilmstripDockPosition

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var centerID: MediaItem.ID?
    @State private var isScrubbing = false

    private var horizontal: Bool { position == .bottom }

    var body: some View {
        GeometryReader { geometry in
            let length = horizontal ? geometry.size.width : geometry.size.height
            let size = FilmstripScrubberThumbnail.size(for: position)
            // Pad the stack itself. Changing the scroll view's safe area during
            // rotation makes it compensate again for the new navigation bar.
            let inset = max(0, (length - (horizontal ? size.width : size.height)) / 2)
            ScrollView(horizontal ? .horizontal : .vertical) {
                if horizontal {
                    LazyHStack(spacing: 2) { thumbnails }
                        .scrollTargetLayout()
                        .padding(.horizontal, inset)
                } else {
                    LazyVStack(spacing: 2) { thumbnails }
                        .scrollTargetLayout()
                        .padding(.vertical, inset)
                }
            }
            .modifier(AlignThumbnails())
            .scrollPosition(id: $centerID, anchor: .center)
            .scrollIndicators(.hidden)
            .modifier(ScrubActivity(isScrubbing: $isScrubbing))
            .accessibilityIdentifier("Thumbnails")
            .onChange(of: geometry.size, initial: true) {
                isScrubbing = false
                centerID = session.selectedItem?.id
            }
            .onChange(of: centerID) { _, id in
                guard isScrubbing, let id, id != session.selectedItemID,
                      session.cullingSequence.index(for: id) != nil else { return }
                session.selectItemDirectly(id: id)
            }
            .onChange(of: session.selectedItem?.id) { _, id in
                guard let id, id != centerID else { return }
                isScrubbing = false
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    centerID = id
                }
            }
        }
    }

    private var thumbnails: some View {
        ForEach(session.visibleItems) { item in
            FilmstripThumbnailCellContainerView(item: item, session: session, dockPosition: position)
        }
    }
}

private struct AlignThumbnails: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.scrollTargetBehavior(.viewAligned(anchor: .center))
        } else {
            content.scrollTargetBehavior(.viewAligned)
        }
    }
}

private struct ScrubActivity: ViewModifier {
    @Binding var isScrubbing: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.onScrollPhaseChange { _, phase in
                isScrubbing = phase == .interacting || phase == .decelerating
            }
        } else {
            // iOS 17 doesn't report deceleration. Keep following the center
            // after lift-off until an external selection or a resize.
            content.simultaneousGesture(
                DragGesture(minimumDistance: 5)
                    .onChanged { _ in isScrubbing = true }
            )
        }
    }
}

struct FilmstripScrubberThumbnail: View {
    let item: MediaItem
    let curation: CurationMetadata
    let syncState: SyncState
    let isSelected: Bool
    let position: FilmstripDockPosition
    let image: CGImage?

    static func size(for position: FilmstripDockPosition) -> CGSize {
        position == .bottom ? CGSize(width: 44, height: 54) : CGSize(width: 72, height: 58)
    }

    var body: some View {
        let size = Self.size(for: position)
        let bounds = CGSize(
            width: position == .right && !isSelected ? size.width - 12 : size.width,
            height: position == .bottom && !isSelected ? size.height - 10 : size.height
        )
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        Rectangle()
            .fill(.quaternary)
            .frame(width: bounds.width, height: bounds.height)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: item.kind == .video ? "video" : "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .overlay {
                ThumbnailBadges(item: item, curation: curation, syncState: syncState, size: bounds)
            }
            .clipShape(shape)
            .overlay {
                if isSelected {
                    shape.strokeBorder(.white, lineWidth: 3)
                    shape.strokeBorder(.tint, lineWidth: 2)
                }
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
    }
}
#endif
