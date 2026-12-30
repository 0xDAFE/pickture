import SwiftUI

/// Both platforms follow selection. Only touch scrolling changes the selected item.
struct FilmstripScrubber: View {
    let session: CullingSession
    let position: FilmstripDockPosition

    @State private var centerID: MediaItem.ID?
    #if os(iOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @GestureState private var dragTranslation: CGSize = .zero
    @Binding var isScrubbing: Bool
    #else
    private let isScrubbing = false
    #endif

    private var horizontal: Bool { position == .bottom }

    #if os(iOS)
    // The first and last targets can both sit at center. Start at the same
    // fraction of the scroll range as the opened photo, including in RTL.
    private var startingAnchor: UnitPoint {
        let sequence = session.cullingSequence
        guard let id = session.selectedItem?.id, let index = sequence.index(for: id),
              sequence.items.count > 1 else { return .topLeading }
        let fraction = CGFloat(index) / CGFloat(sequence.items.count - 1)
        return horizontal ? UnitPoint(x: fraction, y: 0.5) : UnitPoint(x: 0.5, y: fraction)
    }
    #endif

    var body: some View {
        GeometryReader { geometry in
            let length = horizontal ? geometry.size.width : geometry.size.height
            #if os(iOS)
            let slot = FilmstripThumbnailLayout(position: position).slot
            let interval = horizontal ? slot.width : slot.height
            // Pad the stack itself. Changing the scroll view's safe area during
            // rotation makes it compensate again for the new navigation bar.
            let inset = max(0, (length - interval) / 2)
            #endif
            ScrollView(horizontal ? .horizontal : .vertical) {
                #if os(iOS)
                FilmstripThumbnails(session: session, position: position, spacing: 0)
                    .padding(horizontal ? .horizontal : .vertical, inset)
                #else
                FilmstripThumbnails(session: session, position: position, spacing: 8)
                    .padding(.horizontal, horizontal ? 12 : 8)
                    .padding(.vertical, horizontal ? 8 : 12)
                #endif
            }
            .scrollPosition(id: $centerID, anchor: .center)
            #if os(iOS)
            .defaultScrollAnchor(startingAnchor)
            .scrollTargetBehavior(AlignThumbnails(
                interval: interval,
                translation: horizontal ? dragTranslation.width * (layoutDirection == .rightToLeft ? -1 : 1)
                    : dragTranslation.height
            ))
            .simultaneousGesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($dragTranslation) { value, state, _ in state = value.translation })
            .scrollIndicators(.hidden)
            .modifier(ScrubActivity(isScrubbing: $isScrubbing, centerID: centerID))
            .onDisappear { isScrubbing = false }
            .onChange(of: centerID) { _, id in
                guard isScrubbing, let id, id != session.selectedItemID,
                      session.cullingSequence.index(for: id) != nil else { return }
                session.selectItemDirectly(id: id)
            }
            #endif
            .accessibilityIdentifier("Thumbnails")
            .onChange(of: length, initial: true) {
                if !isScrubbing { centerID = session.selectedItem?.id }
            }
            .onChange(of: session.selectedItem?.id) { _, id in
                guard !isScrubbing, let id, id != centerID else { return }
                #if os(macOS)
                // Keep keyboard selection visible even when the window is inactive.
                centerID = id
                #else
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    centerID = id
                }
                #endif
            }
        }
    }
}

#if os(iOS)
/// The scroll targets keep a constant pitch, even as the selected image expands.
/// Move the buttons on either side together so only the two adjacent gaps grow.
struct FilmstripThumbnailLayout {
    let position: FilmstripDockPosition

    private let gap: CGFloat = 3
    private let selectionGap: CGFloat = 13
    private let expansion: CGFloat = 10

    var slot: CGSize {
        position == .bottom ? CGSize(width: 46, height: 44) : CGSize(width: 72, height: 60)
    }

    var neighborOffset: CGFloat { selectionGap - gap + expansion / 2 }

    func imageSize(selected: Bool) -> CGSize {
        let extra = selected ? expansion : 0
        return position == .bottom
            ? CGSize(width: slot.width - gap + extra, height: selected ? slot.height : 36)
            : CGSize(width: selected ? slot.width : 60, height: slot.height - gap + extra)
    }
}

private struct AlignThumbnails: ScrollTargetBehavior {
    let interval: CGFloat
    let translation: CGFloat

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        // A programmatic selection targets the cell itself, already anchored at its center.
        guard target.anchor == nil else { return }
        // The first cell is already centered by the stack padding. Every other
        // center is a whole number of thumbnail intervals from that origin.
        let axis: WritableKeyPath<CGPoint, CGFloat> = context.axes.contains(.horizontal) ? \.x : \.y
        let proposed = target.rect.origin[keyPath: axis]
        let initial = context.originalTarget.rect.origin[keyPath: axis]
        // A held drag can lose its first stretch before scrolling starts.
        // Use the full finger travel at rest and preserve native momentum on a flick.
        let position = context.velocity == .zero && translation != 0 ? initial - translation : proposed
        target.rect.origin[keyPath: axis] = (position / interval).rounded() * interval
    }
}

private struct ScrubActivity: ViewModifier {
    @GestureState private var dragging = false
    @Binding var isScrubbing: Bool
    let centerID: MediaItem.ID?

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.onScrollPhaseChange { _, phase in
                isScrubbing = phase == .interacting || phase == .decelerating
            }
        } else {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 5)
                    .updating($dragging) { _, active, _ in active = true }
            )
            .onChange(of: dragging) {
                if dragging { isScrubbing = true }
            }
            // iOS 17 has no scroll phases. Keep following deceleration until
            // the center stops changing, cancelling the wait on every new tile.
            .task(id: dragging ? nil : (centerID ?? "")) {
                guard !dragging, isScrubbing else { return }
                do {
                    try await Task.sleep(for: .milliseconds(200))
                    isScrubbing = false
                } catch {
                    // The strip moved again or disappeared.
                }
            }
        }
    }
}
#endif
