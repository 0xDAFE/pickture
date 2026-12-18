#if os(iOS)
import SwiftUI

struct FilmstripDrawer: View {
    let session: CullingSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @ScaledMetric(relativeTo: .caption) private var captionHeight: CGFloat = 16
    @State private var expanded = true
    @GestureState private var translation = CGSize.zero

    static let handleWidth: CGFloat = 64
    static let handleClearance = handleWidth + 12

    var body: some View {
        GeometryReader { geometry in
            let position = CullingLayoutCalculator.drawerPosition(
                in: geometry.size, override: session.filmstripDockOverride
            )
            let side = position == .right
            let extent = side ? 140 : 102 + max(16, captionHeight)
            let amount = (expanded ? extent : 0) - position.drawerTravel(translation)
            let reveal = min(extent, max(0, amount))
            let layout = side ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                FilmstripMainCanvasSection(session: session)
                    .overlay(alignment: .bottomTrailing) {
                        if !session.isPhotoFocusModeEnabled {
                            handle(for: position)
                                .padding(.trailing, 8)
                                .padding(.bottom, session.selectedItem?.kind == .video ? 6 : 16)
                        }
                    }

                // Clip a fixed-size strip so thumbnail cells don't reflow during a drag.
                if !session.isPhotoFocusModeEnabled && (expanded || reveal > 0) {
                    FilmstripThumbnailStripSection(session: session, position: position)
                        .frame(width: side ? extent : nil, height: side ? nil : extent)
                        .background(.bar)
                        .frame(width: side ? reveal : nil, height: side ? nil : reveal, alignment: .topLeading)
                        .clipped()
                        .accessibilityHidden(!expanded)
                        .allowsHitTesting(expanded)
                        .transition(reduceMotion ? .identity : .move(edge: side ? .trailing : .bottom))
                }
            }
            .clipped()
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: expanded)
        }
    }

    private func handle(for position: FilmstripDockPosition) -> some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "film")
                Image(systemName: position == .right
                      ? (expanded ? "chevron.forward" : "chevron.backward")
                      : (expanded ? "chevron.down" : "chevron.up"))
                    .font(.caption.bold())
            }
            .font(.body.weight(.medium))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(.white)
            .frame(width: Self.handleWidth, height: 44)
            .background(.black.opacity(0.84), in: Capsule())
            .overlay { Capsule().strokeBorder(.white.opacity(0.36)) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("FilmstripDrawer")
        .accessibilityLabel(expanded ? "Hide thumbnails" : "Show thumbnails")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        // Use global coordinates because the handle travels with the edge of the canvas.
        .highPriorityGesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .updating($translation) { value, state, _ in
                state = logicalTranslation(value.translation)
            }
            .onEnded { value in
                if let target = position.expansionAfterDrag(logicalTranslation(value.translation)) {
                    expanded = target
                }
            })
    }

    private func logicalTranslation(_ size: CGSize) -> CGSize {
        CGSize(width: layoutDirection == .rightToLeft ? -size.width : size.width, height: size.height)
    }
}
#endif
