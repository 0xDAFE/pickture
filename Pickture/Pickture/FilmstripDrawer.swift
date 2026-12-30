#if os(iOS)
import SwiftUI

struct FilmstripDrawer: View {
    let session: CullingSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var isScrubbing = false
    @State private var expanded = true
    @Binding var showsInfo: Bool
    @GestureState private var translation = CGSize.zero

    var body: some View {
        GeometryReader { geometry in
            let position = CullingLayoutCalculator.drawerPosition(
                in: geometry.size, override: session.filmstripDockOverride
            )
            let focused = session.isPhotoFocusModeEnabled
            VStack(spacing: 0) {
                mediaAndThumbnails(position: position)
                if !focused {
                    footer(position: position)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: focused)
        }
        .ignoresSafeArea(.container, edges: session.isPhotoFocusModeEnabled ? .all : [])
        // Keep the backdrop under the status bar as the navigation bar returns.
        .background {
            Color(uiColor: .systemBackground)
                .overlay(Color.black.opacity(session.isPhotoFocusModeEnabled ? 1 : 0))
                .ignoresSafeArea(.container)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: session.isPhotoFocusModeEnabled)
        }
        .onChange(of: session.isPhotoFocusModeEnabled) { _, focused in
            if focused {
                showsInfo = false
                session.isSearchFieldFocused = false
            }
        }
    }

    private func mediaAndThumbnails(position: FilmstripDockPosition) -> some View {
        let side = position == .right
        let extent: CGFloat = side ? 86 : 50
        let amount = (expanded ? extent : 0) - position.drawerTravel(translation)
        let reveal = min(extent, max(0, amount))
        let layout = side ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))

        return layout {
            FilmstripMainCanvasSection(session: session, onShowInfo: { showsInfo = true })
                .environment(\.isFilmstripScrubbing, isScrubbing)

            // Clip a fixed-size strip so thumbnail cells don't reflow during a drag.
            if !session.isPhotoFocusModeEnabled && (expanded || reveal > 0) {
                FilmstripScrubber(session: session, position: position, isScrubbing: $isScrubbing)
                    .id(position)
                    .frame(width: side ? extent : nil, height: side ? nil : extent)
                    .frame(width: side ? reveal : nil, height: side ? nil : reveal, alignment: .topLeading)
                    .clipped()
                    .accessibilityHidden(!expanded)
                    .allowsHitTesting(expanded)
                    .transition(.opacity)
            }
        }
        .clipped()
        .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: expanded)
    }

    private func footer(position: FilmstripDockPosition) -> some View {
        HStack(spacing: 0) {
            Button {
                showsInfo.toggle()
            } label: {
                Image(systemName: showsInfo ? "info.circle.fill" : "info.circle")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Info")
            .accessibilityIdentifier("MediaInfo")
            .help("Show Info (⌘I)")

            Spacer(minLength: 0)
            if let item = session.selectedItem {
                FilmstripCurationBarView(
                    item: item,
                    session: session,
                    isCompactLayout: horizontalSizeClass == .compact || verticalSizeClass == .compact,
                    isCompactHeight: verticalSizeClass == .compact
                )
                .layoutPriority(1)
            }
            Spacer(minLength: 0)
            handle(for: position)
        }
        .font(.title3)
        .padding(.horizontal, horizontalSizeClass == .compact ? 6 : 16)
    }

    private func handle(for position: FilmstripDockPosition) -> some View {
        Button {
            expanded.toggle()
        } label: {
            Image(systemName: position == .right
                  ? (expanded ? "sidebar.right" : "rectangle.righthalf.inset.filled")
                  : (expanded ? "rectangle.bottomthird.inset.filled" : "rectangle"))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("FilmstripDrawer")
        .accessibilityLabel(expanded ? "Hide thumbnails" : "Show thumbnails")
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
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
