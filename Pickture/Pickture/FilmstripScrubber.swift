import SwiftUI

/// Both platforms follow selection. Only touch scrolling changes the selected item.
struct FilmstripScrubber: View {
    let session: CullingSession
    let position: FilmstripDockPosition

    @State private var centerID: MediaItem.ID?
    #if os(iOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var isScrubbing: Bool
    #else
    private let isScrubbing = false
    #endif

    private var horizontal: Bool { position == .bottom }

    var body: some View {
        GeometryReader { geometry in
            let length = horizontal ? geometry.size.width : geometry.size.height
            #if os(iOS)
            let size = FilmstripThumbnail.scrubberSize(for: position)
            // Pad the stack itself. Changing the scroll view's safe area during
            // rotation makes it compensate again for the new navigation bar.
            let inset = max(0, (length - (horizontal ? size.width : size.height)) / 2)
            #endif
            ScrollView(horizontal ? .horizontal : .vertical) {
                #if os(iOS)
                FilmstripThumbnails(session: session, position: position, spacing: 2)
                    .padding(horizontal ? .horizontal : .vertical, inset)
                #else
                FilmstripThumbnails(session: session, position: position, spacing: 8)
                    .padding(.horizontal, horizontal ? 12 : 8)
                    .padding(.vertical, horizontal ? 8 : 12)
                #endif
            }
            .scrollPosition(id: $centerID, anchor: .center)
            #if os(iOS)
            .modifier(AlignThumbnails())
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
