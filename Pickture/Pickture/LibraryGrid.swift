import SwiftUI

enum LibraryGridStyle: String, CaseIterable {
    case square, aspectRatio, details

    var title: String {
        switch self {
        case .square: "Square Grid"
        case .aspectRatio: "Aspect Ratio Grid"
        case .details: "Grid with Ratings"
        }
    }

    var symbol: String {
        switch self {
        case .square: "square.grid.3x3"
        case .aspectRatio: "rectangle.grid.3x2"
        case .details: "star"
        }
    }
}

#if os(iOS)
enum LibraryZoom: Int, CaseIterable {
    case overview, small, medium, large, extraLarge

    // A step must change the number of columns. A narrow window can have
    // fewer distinct sizes, particularly with the rating buttons visible.
    func zoomed(by scale: CGFloat, width: CGFloat, style: LibraryGridStyle) -> Self {
        guard scale.isFinite, scale > 0, scale >= 1.2 || scale <= 0.83 else { return self }
        let step = scale > 1 ? 1 : -1
        let columns = columnCount(width: width, style: style)
        var level = rawValue + step
        while let candidate = Self(rawValue: level) {
            if candidate.columnCount(width: width, style: style) != columns { return candidate }
            level += step
        }
        return self
    }

    func columnCount(width: CGFloat, style: LibraryGridStyle) -> Int {
        guard width.isFinite, width > 0 else { return 1 }
        let targetWidth: CGFloat = switch self {
        case .overview: 62
        case .small: 86
        case .medium: 130
        case .large: 195
        case .extraLarge: 345
        }
        // Leave space for the inline curation controls in the detailed grid.
        let maxColumns = style == .details ? floor((width - 6) / (4 * 44 + 6)) : floor(width / 50)
        return Int(max(1, min(24, maxColumns, (width / targetWidth).rounded())))
    }
}

struct LibraryGridPreferences: DynamicProperty {
    @AppStorage("library.gridStyle") var style = LibraryGridStyle.square
    @AppStorage("library.zoom") var zoom = LibraryZoom.medium
}

struct LibraryStylePicker: View {
    @Binding var selection: LibraryGridStyle

    var body: some View {
        Picker("Grid Layout", selection: $selection) {
            ForEach(LibraryGridStyle.allCases, id: \.self) { style in
                Label(style.title, systemImage: style.symbol).tag(style)
            }
        }
    }
}

struct LibraryGridOptions: View {
    let width: CGFloat
    private var preferences = LibraryGridPreferences()

    var body: some View {
        let smaller = preferences.zoom.zoomed(by: 0.5, width: width, style: preferences.style)
        let larger = preferences.zoom.zoomed(by: 2, width: width, style: preferences.style)
        ControlGroup {
            Button("Zoom Out", systemImage: "minus.magnifyingglass") {
                preferences.zoom = smaller
            }
            .disabled(smaller == preferences.zoom)
            Button("Zoom In", systemImage: "plus.magnifyingglass") {
                preferences.zoom = larger
            }
            .disabled(larger == preferences.zoom)
        }
        LibraryStylePicker(selection: preferences.$style)
            .pickerStyle(.inline)
    }
}

struct LibraryGrid: View {
    let session: CullingSession
    let customColumns: [GridItem]?
    private var preferences = LibraryGridPreferences()

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollID: MediaItem.ID?
    @State private var zoomAnchor = UnitPoint.top
    @State private var pinchTarget: MediaItem.ID?
    @GestureState private var pinch: MagnifyGesture.Value?

    var body: some View {
        GeometryReader { geometry in
            let style = preferences.style
            let scale = pinch?.magnification ?? 1
            let count = preferences.zoom.columnCount(width: geometry.size.width, style: style)
            let spacing: CGFloat = style == .details ? 6 : 2
            let columns = customColumns ?? Array(repeating: GridItem(.flexible(), spacing: spacing), count: count)
            ScrollViewReader { proxy in
                ScrollView {
                    MediaGrid(
                        session: session, columns: columns, spacing: spacing, style: style,
                        pinchLocation: pinch?.startLocation, onPinchTarget: { pinchTarget = $0 }
                    )
                    .padding(.horizontal, style == .details ? 6 : 0)
                    .scrollTargetLayout()
                    LibraryFooter(session: session)
                }
                .scrollPosition(id: $scrollID, anchor: zoomAnchor)
                .scrollDismissesKeyboard(.interactively)
                .modifier(GridScrollActivityModifier(onScrollActivity: session.notifyGridScrollingActivity))
                .scaleEffect(reduceMotion ? 1 : min(1.16, max(0.86, scale)), anchor: pinch?.startAnchor ?? .center)
                .highPriorityGesture(zoomGesture(width: geometry.size.width))
                .onChange(of: pinch == nil) { _, ended in
                    if ended { pinchTarget = nil }
                }
                .sensoryFeedback(.selection, trigger: preferences.zoom.zoomed(
                    by: scale, width: geometry.size.width, style: style
                )) { _, value in
                    value != preferences.zoom
                }
                .background {
                    GridScrollSyncView(
                        session: session, proxy: proxy, reduceMotion: reduceMotion,
                        hasScrollPosition: scrollID != nil
                    )
                }
            }
        }
    }

    private func zoomGesture(width: CGFloat) -> some Gesture {
        MagnifyGesture()
            .updating($pinch) { value, state, _ in state = value }
            .onEnded { value in
                let zoom = preferences.zoom.zoomed(
                    by: value.magnification, width: width, style: preferences.style
                )
                guard zoom != preferences.zoom else { return }
                withAnimation(reduceMotion ? nil : .snappy) {
                    // Let the scroll view carry this item through the grid's reflow.
                    // Scrolling to it before the new columns are laid out loses the anchor.
                    if let pinchTarget, session.cullingSequence.index(for: pinchTarget) != nil {
                        zoomAnchor = value.startAnchor
                        scrollID = pinchTarget
                    }
                    preferences.zoom = zoom
                }
            }
    }
}

private struct LibraryFooter: View {
    let session: CullingSession

    var body: some View {
        let videos = session.visibleVideoCount
        let pairs = session.visibleMediaPairCount
        let photos = session.visibleItems.count - videos
        VStack(spacing: 4) {
            let counts = [
                photos > 0 ? "\(photos.formatted()) Photo\(photos == 1 ? "" : "s")" : nil,
                videos > 0 ? "\(videos.formatted()) Video\(videos == 1 ? "" : "s")" : nil
            ].compactMap { $0 }
            Text(counts.joined(separator: ", "))
                .font(.subheadline.weight(.medium))
            if pairs > 0 {
                Text("\(pairs) RAW Pair\(pairs == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            MetadataIndexingIndicatorView(session: session)
        }
        .padding(.vertical, 22)
        .accessibilityElement(children: .combine)
    }
}
#endif
