import AVKit
import CoreGraphics
import Foundation
import SwiftUI
#if canImport(AppKit)
import AppKit
#endif
#if canImport(UIKit)
import UIKit
#endif

struct FilmstripView: View {
    let session: CullingSession

    @ScaledMetric(relativeTo: .caption) private var bottomDockHeight: CGFloat = 138
    @ScaledMetric(relativeTo: .caption) private var rightDockWidth: CGFloat = 144

    var body: some View {
        VStack(spacing: 0) {
            FilmstripConflictBannerView(session: session)
            #if os(iOS)
            FilmstripDrawer(session: session)
            #else
            let side = session.filmstripDockPosition == .right
            let layout = side ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                FilmstripMainCanvasSection(session: session)
                Divider()
                FilmstripThumbnailStripSection(session: session, position: session.filmstripDockPosition)
                    .frame(width: side ? max(144, rightDockWidth) : nil, height: side ? nil : max(138, bottomDockHeight))
                    .background(.bar)
            }
            #endif
        }
    }
}

private struct FilmstripConflictBannerView: View {
    let session: CullingSession

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if session.conflictedItemsCount > 0 {
            let shouldStack = horizontalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize
            let layout = shouldStack
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 12))

            layout {
                HStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(session.conflictedItemsCount) Conflict\(session.conflictedItemsCount == 1 ? "" : "s") Detected")
                            .font(.caption.weight(.semibold))
                        Text("External changes diverged from local edits.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if !shouldStack {
                    Spacer()
                }

                Button("Resolve…") {
                    session.activeConflictItemID = session.selectedItemID
                    session.isConflictSheetPresented = true
                }
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                #if os(macOS)
                .controlSize(.mini)
                #else
                .controlSize(.small)
                #endif
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.15))

            Divider()
        }
    }
}

private struct FilmstripZoomPercentKey: PreferenceKey {
    static let defaultValue: Int? = nil

    static func reduce(value: inout Int?, nextValue: () -> Int?) {
        value = nextValue() ?? value
    }
}

struct FilmstripMainCanvasSection: View {
    let session: CullingSession
    var onShowInfo: () -> Void = {}

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var isCompactWidth: Bool {
        horizontalSizeClass == .compact
    }

    private var isCompactHeight: Bool {
        verticalSizeClass == .compact
    }

    private var usesDedicatedCurationFooter: Bool {
        session.selectedItem?.kind == .video
    }

    var body: some View {
        VStack(spacing: 0) {
            mainCanvasArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            #if os(macOS)
            if usesDedicatedCurationFooter, let currentItem = session.selectedItem {
                curationRow(for: currentItem)
            }
            #endif
        }
        #if os(macOS)
        .background(Color.black.opacity(0.92), ignoresSafeAreaEdges: [.leading, .bottom])
        #endif
    }

    #if os(macOS)
    private func curationRow(for item: MediaItem) -> some View {
        FilmstripCurationBarView(
            item: item,
            session: session,
            isCompactLayout: isCompactWidth || isCompactHeight,
            isCompactHeight: isCompactHeight
        )
        .frame(maxWidth: .infinity)
    }
    #endif

    // MARK: - Main Canvas Area

    @ViewBuilder
    private var mainCanvasArea: some View {
        if let currentItem = session.selectedItem {
            #if os(iOS)
            FilmstripActiveMediaCanvas(item: currentItem, session: session, onShowInfo: onShowInfo)
            #else
            GeometryReader { geo in
                let zoneWidth = CullingLayoutCalculator.borderTapZoneWidth(for: geo.size.width)

                ZStack {
                    Color.black.opacity(0.92)

                    FilmstripActiveMediaCanvas(item: currentItem, session: session, onShowInfo: onShowInfo)

                    // BorderTapNavigation Edge Tap Zones (applies across both image and video)
                    if session.isBorderTapNavigationEnabled {
                        FilmstripBorderTapOverlayView(
                            session: session,
                            zoneWidth: zoneWidth,
                            isCompactHeight: isCompactHeight
                        )
                    }
                }
                .overlayPreferenceValue(FilmstripZoomPercentKey.self) { percent in
                    VStack(alignment: .trailing, spacing: 0) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(currentItem.displayFileName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                if !currentItem.relativeDirectoryPath.isEmpty {
                                    Text(currentItem.relativeDirectoryPath)
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.7))
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))

                            Spacer()

                            if currentItem.isMediaPair || currentItem.hasRAWFile {
                                FilmstripRepresentationControls(item: currentItem, session: session)
                            }
                        }
                        .padding(isCompactHeight ? 8 : 12)

                        if let percent {
                            Text("\(percent)%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(.black.opacity(0.65), in: Capsule())
                                .padding(.trailing, isCompactHeight ? 8 : 12)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }

                        Spacer()

                        if !usesDedicatedCurationFooter {
                            curationRow(for: currentItem)
                                .padding(.bottom, 12)
                        }
                    }
                    .opacity(session.isPhotoFocusModeEnabled ? 0 : 1)
                    .allowsHitTesting(!session.isPhotoFocusModeEnabled)
                    .accessibilityHidden(session.isPhotoFocusModeEnabled)
                }
            }
            #endif
        } else {
            ContentUnavailableView(
                "No Item Selected",
                systemImage: "photo.on.rectangle",
                description: Text("Select an item in the filmstrip or grid to preview.")
            )
        }
    }
}

#if os(iOS)
/// Keep a stable home for the preview's failure alert and dismissal handler.
/// Only the controls leave the view and accessibility hierarchies in full screen.
private struct ViewerControlVisibility: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        ZStack {
            if !hidden { content }
        }
    }
}

private struct ViewerOverlay: View {
    let item: MediaItem
    let session: CullingSession
    let zoomPercent: Int?

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            if item.hasRAWFile {
                FilmstripRepresentationControls(item: item, session: session)
            }
            Spacer(minLength: 0)
            VStack(alignment: .trailing) {
                if let zoomPercent {
                    Text("\(zoomPercent)%")
                        .monospacedDigit()
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.64), in: Capsule())
                        .accessibilityHidden(true)
                }
                if session.isSwipeModeEnabled {
                    Label("Swipe Culling", systemImage: "hand.draw.fill")
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.64), in: Capsule())
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.vertical, 8)
            .allowsHitTesting(false)
            .modifier(ViewerControlVisibility(hidden: session.isPhotoFocusModeEnabled))
        }
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}
#endif

private struct FilmstripActiveMediaCanvas: View {
    let item: MediaItem
    let session: CullingSession
    let onShowInfo: () -> Void

    var body: some View {
        if item.kind == .video {
            FilmstripVideoCanvasView(url: item.primaryFile.url, item: item, session: session, onShowInfo: onShowInfo)
                .id(item.id)
        } else {
            FilmstripImageCanvasView(item: item, session: session, onShowInfo: onShowInfo)
                .id(item.id)
        }
    }
}

private struct FilmstripBorderTapOverlayView: View {
    let session: CullingSession
    let zoneWidth: CGFloat
    let isCompactHeight: Bool

    var body: some View {
        HStack {
            Button {
                session.selectPreviousItem()
            } label: {
                Color.white.opacity(0.001)
                    .frame(width: max(zoneWidth, 44))
                    #if os(macOS)
                    .overlay(alignment: .leading) {
                        if !session.isPhotoFocusModeEnabled && session.canSelectPreviousItem {
                            Image(systemName: "chevron.left")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 10)
                                .background(.black.opacity(0.4), in: Capsule())
                                .shadow(color: .black.opacity(0.35), radius: 3, x: 0, y: 1)
                                .padding(.leading, 8)
                                .accessibilityHidden(true)
                        }
                    }
                    #endif
            }
            .buttonStyle(.plain)
            .disabled(!session.canSelectPreviousItem)
            .accessibilityLabel("Previous Item")
            .accessibilityHint("Navigates to the previous item")

            Spacer()

            Button {
                session.selectNextItem()
            } label: {
                Color.white.opacity(0.001)
                    .frame(width: max(zoneWidth, 44))
                    #if os(macOS)
                    .overlay(alignment: .trailing) {
                        if !session.isPhotoFocusModeEnabled && session.canSelectNextItem {
                            Image(systemName: "chevron.right")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 10)
                                .background(.black.opacity(0.4), in: Capsule())
                                .shadow(color: .black.opacity(0.35), radius: 3, x: 0, y: 1)
                                .padding(.trailing, 8)
                                .accessibilityHidden(true)
                        }
                    }
                    #endif
            }
            .buttonStyle(.plain)
            .disabled(!session.canSelectNextItem)
            .accessibilityLabel("Next Item")
            .accessibilityHint("Navigates to the next item")
        }
        .padding(.vertical, isCompactHeight ? 44 : 72)
    }
}

struct FilmstripCurationBarView: View {
    let item: MediaItem
    let session: CullingSession
    let isCompactLayout: Bool
    let isCompactHeight: Bool

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var curationFeedbackCounter = 0

    private var tools = FilmstripRatingPreferences()

    private let buttonWidth: CGFloat = 44

    private let buttonHeight: CGFloat = 44

    private var isFooter: Bool {
        isCompactLayout || item.kind == .video
    }

    private var capsuleFill: Color {
        #if os(iOS)
        Color.clear
        #else
        Color.black.opacity(0.65)
        #endif
    }

    var body: some View {
        if tools.automatic || tools.stars || tools.flags || tools.colors {
            controls
                .frame(maxWidth: isFooter ? .infinity : nil)
                #if os(iOS)
                .font(.title3)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                #else
                .environment(\.colorScheme, .dark)
                .padding(.horizontal, isCompactLayout ? 8 : 6)
                .padding(.vertical, isFooter ? (isCompactHeight ? 4 : 6) : 0)
                #endif
        }
    }

    private var controls: some View {
        let curation = session.curationMetadata(for: item)
        let stars = starRatingCapsule(for: item, curation: curation, minButtonWidth: buttonWidth, minButtonHeight: buttonHeight)
        let flags = pickFlagCapsule(for: item, curation: curation, minButtonWidth: buttonWidth, minButtonHeight: buttonHeight)
        let colors = colorLabelCapsule(for: item, curation: curation, minButtonWidth: buttonWidth, minButtonHeight: buttonHeight)

        @ViewBuilder var selectedTools: some View {
            if tools.automatic || tools.stars { stars }
            if tools.automatic || tools.flags { flags }
            if tools.automatic || tools.colors { colors }
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: isCompactLayout ? 8 : 12) { selectedTools }

            if tools.automatic {
                #if os(iOS)
                HStack(spacing: 8) {
                    stars
                    flags
                    colorMenu(curation)
                }
                HStack(spacing: 0) {
                    starMenu(curation)
                    flags
                    colorMenu(curation)
                }
                #endif
                flags
            } else {
                if tools.stars && tools.flags && tools.colors {
                    VStack(spacing: 6) {
                        stars
                        HStack(spacing: 8) {
                            flags
                            colors
                        }
                    }
                }

                VStack(spacing: 6) { selectedTools }

                // Explicit tool selections may be wider than a compact canvas.
                ScrollView(.horizontal) {
                    HStack(spacing: 8) { selectedTools }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Curation Controls")
        .sensoryFeedback(.selection, trigger: curationFeedbackCounter)
    }

    #if os(iOS)
    private func starMenu(_ curation: CurationMetadata) -> some View {
        Menu {
            Picker("Rating", selection: Binding(
                get: { curation.starRating },
                set: { rating in
                    session.setStarRating(rating, for: item)
                    curationFeedbackCounter &+= 1
                }
            )) {
                Text("Unrated").tag(StarRating(0))
                ForEach(1...5, id: \.self) { rating in
                    Text("\(rating) Star\(rating == 1 ? "" : "s")").tag(StarRating(rating))
                }
            }
            .pickerStyle(.inline)
        } label: {
            let rating = curation.starRating.value
            Image(systemName: rating == 0 ? "star" : "star.fill")
                .foregroundStyle(rating == 0 ? Color.primary : .orange)
                .overlay(alignment: .bottomTrailing) {
                    if rating > 0 {
                        Text("\(rating)")
                            .font(.caption2.bold().monospacedDigit())
                            .foregroundStyle(Color(uiColor: .label))
                            .padding(2)
                            .background(.background, in: Circle())
                            .offset(x: 6, y: 5)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Star Rating")
        .accessibilityValue("\(curation.starRating.value) stars")
    }

    private func colorMenu(_ curation: CurationMetadata) -> some View {
        Menu {
            Picker("Color Label", selection: Binding(
                get: { curation.colorLabel },
                set: { label in
                    session.setColorLabel(label, for: item)
                    curationFeedbackCounter &+= 1
                }
            )) {
                ForEach(ColorLabel.allCases, id: \.self) { label in
                    Label(label.displayName, systemImage: label == .none ? "circle.slash" : "circle.fill")
                        .tint(label == .none ? .primary : label.displayColor)
                        .tag(label)
                }
            }
            .pickerStyle(.inline)
        } label: {
            Image(systemName: curation.colorLabel == .none ? "tag" : "tag.fill")
                .foregroundStyle(curation.colorLabel == .none ? Color.primary : curation.colorLabel.displayColor)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Color Label")
        .accessibilityValue(curation.colorLabel.displayName)
    }
    #endif

    private func starRatingCapsule(
        for item: MediaItem,
        curation: CurationMetadata,
        minButtonWidth: CGFloat = 44,
        minButtonHeight: CGFloat = 44
    ) -> some View {
        HStack(spacing: touchAdjustedSpacing(4)) {
            Button {
                session.setStarRating(0, for: item)
                curationFeedbackCounter &+= 1
            } label: {
                Image(systemName: "star.slash")
                    .font(.caption)
                    .foregroundStyle(curation.starRating == 0 ? Color.primary : Color.primary.opacity(0.62))
                    #if !os(macOS)
                    .frame(minWidth: minButtonWidth, minHeight: minButtonHeight)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear Rating")
            .accessibilityValue(curation.starRating == 0 ? "Selected" : "")
            .accessibilityAddTraits(curation.starRating == 0 ? .isSelected : [])
            .help("Clear Rating (0)")

            ForEach(1...5, id: \.self) { star in
                let isActiveStar = star <= curation.starRating.value
                let isExactStar = curation.starRating.value == star
                Button {
                    session.setStarRating(StarRating(star), for: item)
                    curationFeedbackCounter &+= 1
                } label: {
                    Image(systemName: isActiveStar ? "star.fill" : "star")
                        .font(.subheadline)
                        #if os(macOS)
                        .foregroundStyle(isActiveStar ? .yellow : .white.opacity(0.55))
                        #else
                        .foregroundStyle(isActiveStar ? .orange : Color.primary.opacity(0.62))
                        .frame(minWidth: minButtonWidth, minHeight: minButtonHeight)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(star) Star\(star == 1 ? "" : "s")")
                .accessibilityValue(isExactStar ? "Selected" : "")
                .accessibilityAddTraits(isExactStar ? .isSelected : [])
                .help("Set Rating \(star) (\(star))")
            }
        }
        .padding(.horizontal, minButtonWidth < 40 ? 6 : 8)
        #if os(macOS)
        .padding(.vertical, 6)
        #endif
        .background(capsuleFill, in: Capsule())
    }

    private func pickFlagCapsule(
        for item: MediaItem,
        curation: CurationMetadata,
        minButtonWidth: CGFloat = 44,
        minButtonHeight: CGFloat = 44
    ) -> some View {
        HStack(spacing: touchAdjustedSpacing(6)) {
            Button {
                session.setPickFlag(.picked, for: item)
                curationFeedbackCounter &+= 1
            } label: {
                Image(systemName: "flag.fill")
                    .foregroundStyle(curation.pickFlag == .picked ? .white : Color.primary.opacity(0.62))
                    .padding(6)
                    .background(curation.pickFlag == .picked ? Color.green : Color.clear, in: Circle())
                    #if !os(macOS)
                    .frame(minWidth: minButtonWidth, minHeight: minButtonHeight)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Picked")
            .accessibilityValue(curation.pickFlag == .picked ? "Selected" : "")
            .accessibilityAddTraits(curation.pickFlag == .picked ? .isSelected : [])
            .help("Pick (P or +)")

            Button {
                session.setPickFlag(.unflagged, for: item)
                curationFeedbackCounter &+= 1
            } label: {
                Image(systemName: "flag.slash")
                    .foregroundStyle(curation.pickFlag == .unflagged ? .white : Color.primary.opacity(0.62))
                    .padding(6)
                    .background(curation.pickFlag == .unflagged ? Color.secondary : Color.clear, in: Circle())
                    #if !os(macOS)
                    .frame(minWidth: minButtonWidth, minHeight: minButtonHeight)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Unflagged")
            .accessibilityValue(curation.pickFlag == .unflagged ? "Selected" : "")
            .accessibilityAddTraits(curation.pickFlag == .unflagged ? .isSelected : [])
            .help("Unflag (U)")

            Button {
                session.setPickFlag(.rejected, for: item)
                curationFeedbackCounter &+= 1
            } label: {
                Image(systemName: "xmark")
                    .foregroundStyle(curation.pickFlag == .rejected ? .white : Color.primary.opacity(0.62))
                    .padding(6)
                    .background(curation.pickFlag == .rejected ? Color.red : Color.clear, in: Circle())
                    #if !os(macOS)
                    .frame(minWidth: minButtonWidth, minHeight: minButtonHeight)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Rejected")
            .accessibilityValue(curation.pickFlag == .rejected ? "Selected" : "")
            .accessibilityAddTraits(curation.pickFlag == .rejected ? .isSelected : [])
            .help("Reject (X or -)")
        }
        #if os(macOS)
        .padding(.horizontal, minButtonWidth < 40 ? 6 : 8)
        .padding(.vertical, 4)
        #endif
        .background(capsuleFill, in: Capsule())
    }

    private func colorLabelCapsule(
        for item: MediaItem,
        curation: CurationMetadata,
        minButtonWidth: CGFloat = 44,
        minButtonHeight: CGFloat = 44
    ) -> some View {
        let primaryColors: [ColorLabel] = [.red, .yellow, .green, .blue]
        let extraColors: [ColorLabel] = [.orange, .purple, .grey]
        let isExtraSelected = extraColors.contains(curation.colorLabel)

        return HStack(spacing: touchAdjustedSpacing(5)) {
            Button {
                session.setColorLabel(.none, for: item)
                curationFeedbackCounter &+= 1
            } label: {
                Group {
                    if differentiateWithoutColor {
                        Image(systemName: "circle.slash")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(curation.colorLabel == .none ? Color.primary : Color.primary.opacity(0.6))
                    } else {
                        Circle()
                            .strokeBorder(curation.colorLabel == .none ? Color.primary : Color.primary.opacity(0.5), lineWidth: curation.colorLabel == .none ? 2 : 1)
                            .frame(width: 14, height: 14)
                    }
                }
                #if !os(macOS)
                .frame(minWidth: minButtonWidth, minHeight: minButtonHeight)
                .contentShape(Rectangle())
                #endif
            }
            .buttonStyle(.plain)
            .accessibilityLabel("No Color Label")
            .accessibilityValue(curation.colorLabel == .none ? "Selected" : "")
            .accessibilityAddTraits(curation.colorLabel == .none ? .isSelected : [])
            .help("No Color Label")

            ForEach(primaryColors, id: \.self) { color in
                let isSelected = curation.colorLabel == color
                Button {
                    session.setColorLabel(color, for: item)
                    curationFeedbackCounter &+= 1
                } label: {
                    colorLabelIndicatorView(color: color, isSelected: isSelected)
                        #if !os(macOS)
                        .frame(minWidth: minButtonWidth, minHeight: minButtonHeight)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(color.displayName) Label")
                .accessibilityValue(isSelected ? "Selected" : "")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .help("\(color.displayName) Label")
            }

            Menu {
                ForEach(extraColors, id: \.self) { color in
                    Button {
                        session.setColorLabel(color, for: item)
                        curationFeedbackCounter &+= 1
                    } label: {
                        HStack {
                            Circle()
                                .fill(color.displayColor)
                                .frame(width: 8, height: 8)
                            Text(color.displayName)
                            if curation.colorLabel == color {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Group {
                    if isExtraSelected {
                        colorLabelIndicatorView(color: curation.colorLabel, isSelected: true)
                    } else {
                        Image(systemName: "ellipsis.circle")
                            .font(.subheadline)
                            .foregroundStyle(.primary.opacity(0.75))
                    }
                }
                #if !os(macOS)
                .frame(minWidth: minButtonWidth, minHeight: minButtonHeight)
                .contentShape(Rectangle())
                #endif
            }
            #if os(macOS)
            .buttonStyle(.plain)
            #endif
            .accessibilityLabel("More Colors")
            .accessibilityValue(isExtraSelected ? curation.colorLabel.displayName : "None")
            .accessibilityAddTraits(isExtraSelected ? .isSelected : [])
            .accessibilityHint("Choose Orange, Purple, or Grey label")
            .help("More Colors (Orange, Purple, Grey)")
        }
        .padding(.horizontal, minButtonWidth < 40 ? 6 : 8)
        #if os(macOS)
        .padding(.vertical, 6)
        #endif
        .background(capsuleFill, in: Capsule())
    }

    @ViewBuilder
    private func colorLabelIndicatorView(color: ColorLabel, isSelected: Bool) -> some View {
        ColorLabelIndicatorView(
            label: color,
            diameter: differentiateWithoutColor ? 20 : 14,
            showEmptyAsTagIcon: false,
            strokeColor: .primary,
            strokeLineWidth: isSelected ? 2 : 0.5
        )
    }

    private func touchAdjustedSpacing(_ defaultSpacing: CGFloat) -> CGFloat {
        #if os(macOS)
        return defaultSpacing
        #else
        return 0
        #endif
    }
}

struct FilmstripThumbnailStripSection: View {
    let session: CullingSession
    let position: FilmstripDockPosition

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        #if os(iOS)
        FilmstripScrubber(session: session, position: position)
            .id(position)
        #else
        ScrollViewReader { proxy in
            let isHorizontal = position == .bottom
            let axis: Axis.Set = isHorizontal ? .horizontal : .vertical
            ScrollView(axis) {
                if isHorizontal {
                    LazyHStack(spacing: 8) {
                        ForEach(session.visibleItems) { item in
                            FilmstripThumbnailCellContainerView(
                                item: item,
                                session: session,
                                dockPosition: .bottom
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                } else {
                    LazyVStack(spacing: 8) {
                        ForEach(session.visibleItems) { item in
                            FilmstripThumbnailCellContainerView(
                                item: item,
                                session: session,
                                dockPosition: .right
                            )
                            .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(.vertical, 12)
                    .padding(.horizontal, 8)
                }
            }
            .scrollIndicators(.visible, axes: axis)
            .background {
                FilmstripScrollSyncView(session: session, proxy: proxy, reduceMotion: reduceMotion)
                    .id(position)
            }
        }
        #endif
    }
}

struct FilmstripThumbnailCellContainerView: View {
    let item: MediaItem
    let session: CullingSession
    let dockPosition: FilmstripDockPosition

    var body: some View {
        #if os(iOS)
        // Opening Filmstrip directly can show the first item without an explicit selection.
        let selectedID = session.selectedItem?.id
        #else
        let selectedID = session.selectedItemID
        #endif
        FilmstripThumbnailCell(
            item: item,
            curation: session.curationMetadata(for: item),
            syncState: session.syncState(for: item),
            isSelected: selectedID == item.id,
            dockPosition: dockPosition,
            previewSource: session.previewSource,
            cacheGeneration: session.cacheGeneration,
            aspectRatio: session.thumbnailAspectRatio(for: item),
            needsHydration: session.needsHydration(for: item),
            onSelect: {
                session.selectItemDirectly(id: item.id)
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
    }
}

private struct FilmstripScrollSyncView: View {
    let session: CullingSession
    let proxy: ScrollViewProxy
    let reduceMotion: Bool

    var body: some View {
        Color.clear
            .onChange(of: session.selectedItemID, initial: true) { oldID, newID in
                if let newID {
                    if reduceMotion || oldID == newID {
                        proxy.scrollTo(newID, anchor: .center)
                    } else {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
    }
}

// MARK: - Filmstrip Representation Controls

struct FilmstripRepresentationControls: View {
    let item: MediaItem
    let session: CullingSession

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var state: PreviewRepresentation {
        session.previewRepresentation(for: item)
    }

    var body: some View {
        HStack(spacing: 8) {
            representationPill
                #if os(iOS)
                .modifier(ViewerControlVisibility(hidden: session.isPhotoFocusModeEnabled))
                #endif

            if item.hasRAWFile && (session.previewSource == .preferRAW || !item.isMediaPair) {
                FullRAWActionButton(item: item, session: session)
                    .id(item.id)
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: state)
    }

    @ViewBuilder
    private var representationPill: some View {
        if item.isMediaPair {
            Button {
                session.togglePreviewSource()
            } label: {
                pillContent
                    #if !os(macOS)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    #endif
            }
            .buttonStyle(.plain)
            .accessibilityHint("Toggles between Raster and RAW preview")
            .help(state.helpText(isMediaPair: true))
        } else {
            pillContent
                .help(state.helpText(isMediaPair: false))
        }
    }

    @ViewBuilder
    private var pillContent: some View {
        HStack(spacing: 4) {
            Image(systemName: state.iconName)
                .accessibilityHidden(true)
            #if os(iOS)
            Text(state == .raster ? item.preferredFile(for: .preferRaster).fileExtension.uppercased() : state.titleText)
                .font(.caption.weight(.semibold))
            if item.isMediaPair {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.caption2)
                    .accessibilityHidden(true)
            }
            #else
            Text(state.titleText)
                .font(.caption.weight(.bold))
            #endif
        }
        .accessibilityElement(children: .combine)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        #if os(iOS)
        .background(.black.opacity(0.64), in: Capsule())
        #else
        .background(state.backgroundColor, in: Capsule())
        #endif
        .foregroundStyle(.white)
    }
}

// MARK: - PreviewRepresentation Presentation

extension PreviewRepresentation {
    var iconName: String {
        switch self {
        case .raster:
            return "photo.stack"
        case .rawPreview:
            return "viewfinder"
        case .fullRAW:
            return "camera.aperture"
        }
    }

    var titleText: String {
        switch self {
        case .raster:
            return "Raster"
        case .rawPreview:
            return "RAW Preview"
        case .fullRAW:
            return "Full RAW"
        }
    }

    var backgroundColor: Color {
        switch self {
        case .raster:
            return .blue
        case .rawPreview:
            return .orange
        case .fullRAW:
            return .purple
        }
    }

    func helpText(isMediaPair: Bool) -> String {
        switch self {
        case .raster:
            return "Showing paired raster file. Toggle between Raster and RAW (J)"
        case .rawPreview:
            return isMediaPair
                ? "Showing embedded RAW preview. Toggle between Raster and RAW (J)"
                : "Showing embedded RAW preview"
        case .fullRAW:
            return isMediaPair
                ? "Showing 100% demosaiced sensor RAW. Toggle between Raster and RAW (J)"
                : "Showing 100% demosaiced sensor RAW"
        }
    }
}

// MARK: - Full RAW Action Button

struct FullRAWActionButton: View {
    let item: MediaItem
    let session: CullingSession

    @State private var failure: FullRAWFailure?
    @State private var loadTask: Task<Void, Never>?

    var body: some View {
        if !session.isFullRAWLoaded(for: item) {
            let isLoading = session.isLoadingFullRAW(for: item)

            Button {
                guard !isLoading else { return }
                loadTask?.cancel()
                loadTask = Task {
                    _ = await session.loadFullRAW(for: item) { failure = $0 }
                }
            } label: {
                HStack(spacing: 5) {
                    if isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text("Demosaicing RAW…")
                            .font(.caption.weight(.medium))
                    } else {
                        Image(systemName: "camera.aperture")
                            .accessibilityHidden(true)
                        Text("Load Full RAW")
                            .font(.caption.weight(.medium))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                #if os(iOS)
                .background(.black.opacity(0.64), in: Capsule())
                #else
                .background(.ultraThinMaterial, in: Capsule())
                #endif
                .foregroundStyle(.white)
                #if !os(macOS)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                #endif
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .help(isLoading ? "Demosaicing RAW…" : "Load full-resolution RAW image for critical focus inspection")
            #if os(iOS)
            .modifier(ViewerControlVisibility(hidden: session.isPhotoFocusModeEnabled))
            #endif
            .alert(
                "Full RAW unavailable",
                isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }),
                presenting: failure
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { reason in
                switch reason {
                case .insufficientMemory:
                    Text("There isn’t enough memory to open this photo at full resolution. The preview is still available.")
                case .unavailable:
                    Text("Pickture couldn’t decode the full-resolution RAW. Check that the file is accessible and supported.")
                }
            }
            .onDisappear {
                loadTask?.cancel()
                loadTask = nil
            }
        }
    }
}

// MARK: - Swipe Action Badge View

struct SwipeActionBadgeView: View {
    let action: CurationAction
    let direction: SwipeDirection

    private var badgeColor: Color {
        switch direction {
        case .right:
            return .green
        case .left:
            return .red
        }
    }

    private var iconName: String {
        if let flag = action.pickFlagValue {
            switch flag {
            case .picked: return "flag.fill"
            case .rejected: return "xmark"
            case .unflagged: return "flag.slash"
            }
        }
        if let star = action.starRatingValue, star.value > 0 {
            return "star.fill"
        }
        if let label = action.colorLabelValue, label != .none {
            return "tag.fill"
        }
        return direction == .right ? "checkmark.circle.fill" : "xmark.circle.fill"
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.title2.weight(.bold))
                .foregroundStyle(badgeColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(direction == .right ? "SWIPE RIGHT" : "SWIPE LEFT")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .tracking(1)

                Text(action.displayName)
                    .font(.headline.weight(.heavy))
                    .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(.black.opacity(0.85))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(badgeColor, lineWidth: 2.5)
                )
                .shadow(color: badgeColor.opacity(0.5), radius: 14, x: 0, y: 4)
        )
    }
}

// MARK: - Shared Swipe / Pinch / Navigation Gesture & Accessibility Helpers

#if os(iOS)
// MagnifyGesture reports the initial focal point. Follow both fingers
// while they move, retaining their last midpoint when one lifts.
private struct PinchMidpointTracker: ViewModifier {
    @Binding var pinch: FilmstripPinch?

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.simultaneousGesture(SpatialEventGesture().onChanged(updatePinchMidpoint))
        } else {
            content
        }
    }

    @available(iOS 18, *)
    private func updatePinchMidpoint(_ events: SpatialEventCollection) {
        guard pinch != nil else { return }
        let touches = events.filter { $0.kind == .touch && $0.phase == .active }
        guard touches.count == 2 else { return }
        pinch?.location = CGPoint(
            x: (touches[0].location.x + touches[1].location.x) / 2,
            y: (touches[0].location.y + touches[1].location.y) / 2
        )
    }
}
#endif

private struct FilmstripSwipePinchModifier: ViewModifier {
    let item: MediaItem
    let session: CullingSession
    let containerSize: CGSize
    let currentZoom: CGFloat
    let effectiveScale: CGFloat
    let allowBottomTransportClearance: Bool
    @Binding var swipeTranslation: CGFloat
    @Binding var pinch: FilmstripPinch?
    let onShowInfo: () -> Void
    var onZoomPanChanged: ((CGSize) -> Void)? = nil
    var onZoomPanEnded: ((CGSize) -> Void)? = nil
    var onPinchZoomEnded: ((FilmstripPinch) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @GestureState private var isInteracting = false
    @State private var initialPinchTranslation: CGSize = .zero
    @State private var hasCrossedSwipeThreshold = false
    @State private var hasCrossedPinchToGridThreshold = false
    @State private var isExecutingSwipeTransition = false
    @State private var dragAxis: FilmstripDrag?
    @State private var verticalDrag: CGFloat = 0

    private var threshold: CGFloat {
        CullingLayoutCalculator.swipeNavigationThreshold(for: containerSize.width)
    }

    private var isSwipeCullingActive: Bool {
        session.isSwipeModeEnabled && effectiveScale <= 1.0
    }

    private var isSwipeNavActive: Bool {
        !session.isSwipeModeEnabled && effectiveScale <= 1.0
    }

    private var isAtLeading: Bool {
        !session.canSelectPreviousItem
    }

    private var isAtTrailing: Bool {
        !session.canSelectNextItem
    }

    private typealias Interaction = SimultaneousGesture<MagnifyGesture, DragGesture>.Value

    private func eligibleDrag(_ interaction: Interaction) -> DragGesture.Value? {
        guard !isExecutingSwipeTransition, let drag = interaction.second else { return nil }
        if allowBottomTransportClearance && drag.startLocation.y > containerSize.height - 72 {
            return nil
        }
        return drag
    }

    private func interactionChanged(_ interaction: Interaction) {
        if let magnify = interaction.first {
            updatePinch(magnify, translation: interaction.second?.translation)
            return
        }
        guard pinch == nil, let value = eligibleDrag(interaction) else { return }
        if effectiveScale > 1.0 {
            onZoomPanChanged?(value.translation)
            return
        }
        if dragAxis == nil {
            dragAxis = FilmstripDrag(translation: value.translation)
        }
        guard let dragAxis else { return }
        if dragAxis == .vertical {
            #if os(iOS)
            if !reduceMotion {
                verticalDrag = value.translation.height
            }
            #endif
        } else if isSwipeCullingActive {
            swipeTranslation = value.translation.width
            hasCrossedSwipeThreshold = abs(value.translation.width) >= threshold
        } else if isSwipeNavActive {
            swipeTranslation = CullingLayoutCalculator.swipeNavigationTranslation(
                offset: value.translation.width,
                isAtLeadingBoundary: isAtLeading,
                isAtTrailingBoundary: isAtTrailing
            )
            let canCommit = (value.translation.width < 0 && session.canSelectNextItem)
                || (value.translation.width > 0 && session.canSelectPreviousItem)
            hasCrossedSwipeThreshold = canCommit && abs(value.translation.width) >= threshold
        }
    }

    private func interactionEnded(_ interaction: Interaction) {
        hasCrossedSwipeThreshold = false
        // A drag that became a pinch has already contributed to the crop.
        // Commit just once, even if one finger stayed down longer.
        if var finalPinch = pinch {
            if let magnify = interaction.first {
                finalPinch.magnification = magnify.magnification
            }
            endPinch(finalPinch)
            return
        }
        guard let value = eligibleDrag(interaction) else { return }
        if effectiveScale > 1.0 {
            onZoomPanEnded?(value.translation)
            return
        }
        let action = dragAxis?.action(
            translation: value.translation, predicted: value.predictedEndTranslation,
            viewport: containerSize, swipeCulling: session.isSwipeModeEnabled
        )
        dragAxis = nil
        switch action {
        case .curate(let direction):
            commitSwipe(direction)
        case .navigate(.next) where session.canSelectNextItem:
            commitNavigation(direction: .next)
        case .navigate(.previous) where session.canSelectPreviousItem:
            commitNavigation(direction: .previous)
        #if os(iOS)
        case .returnToGrid:
            session.setViewMode(.grid)
        case .showInfo:
            resetSwipeTranslation()
            onShowInfo()
        #endif
        default:
            resetSwipeTranslation()
        }
    }

    private func updatePinch(_ value: MagnifyGesture.Value, translation: CGSize?) {
        if pinch == nil {
            initialPinchTranslation = translation ?? .zero
            dragAxis = nil
            verticalDrag = 0
            if swipeTranslation != 0 { swipeTranslation = 0 }
            hasCrossedSwipeThreshold = false
        }
        var sample = FilmstripPinch(
            start: value.startLocation,
            location: pinch?.location ?? value.startLocation,
            magnification: value.magnification
        )
        #if os(iOS)
        if #unavailable(iOS 18), let translation {
            sample.followDrag(translation, from: initialPinchTranslation)
        }
        #endif
        pinch = sample
        let crossed = CullingLayoutCalculator.shouldCommitPinchToGrid(
            currentZoom: currentZoom, magnification: value.magnification
        )
        if crossed != hasCrossedPinchToGridThreshold { hasCrossedPinchToGridThreshold = crossed }
    }

    private func resetCancelledInteraction() {
        guard !isExecutingSwipeTransition else { return }
        if pinch != nil { pinch = nil }
        if dragAxis != nil { dragAxis = nil }
        if verticalDrag != 0 { verticalDrag = 0 }
        if swipeTranslation != 0 { swipeTranslation = 0 }
        if hasCrossedSwipeThreshold { hasCrossedSwipeThreshold = false }
        if hasCrossedPinchToGridThreshold { hasCrossedPinchToGridThreshold = false }
        onZoomPanChanged?(.zero)
    }

    private func endPinch(_ value: FilmstripPinch) {
        hasCrossedPinchToGridThreshold = false
        if CullingLayoutCalculator.shouldCommitPinchToGrid(currentZoom: currentZoom, magnification: value.magnification) {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                session.setViewMode(.grid)
            }
            pinch = nil
        } else if let onPinchZoomEnded {
            onPinchZoomEnded(value)
        } else {
            withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8)) {
                pinch = nil
            }
        }
    }

    func body(content: Content) -> some View {
        ZStack {
            #if os(iOS)
            if isSwipeNavActive, swipeTranslation != 0, !reduceMotion,
               let index = session.currentSequenceIndex {
                let adjacentIndex = index + (swipeTranslation < 0 ? 1 : -1)
                if session.visibleItems.indices.contains(adjacentIndex) {
                    AdjacentPreview(item: session.visibleItems[adjacentIndex], session: session)
                        .offset(x: swipeTranslation + (swipeTranslation < 0 ? containerSize.width : -containerSize.width))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            #endif

            content
                .scaleEffect(1 - min(0.22, max(0, verticalDrag) / max(1, containerSize.height) * 0.5))
                .offset(y: verticalDrag > 0 ? verticalDrag * 0.8 : max(-44, verticalDrag * 0.24))

            if isSwipeCullingActive {
                if swipeTranslation > 20 {
                    let progress = min(1.0, (swipeTranslation - 20) / max(1.0, threshold - 20))
                    SwipeActionBadgeView(action: session.swipeRightAction, direction: .right)
                        .opacity(Double(progress))
                        .scaleEffect(reduceMotion ? 1.0 : (0.85 + 0.15 * progress))
                        .padding(.top, 40)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .accessibilityHidden(true)
                } else if swipeTranslation < -20 {
                    let progress = min(1.0, (-swipeTranslation - 20) / max(1.0, threshold - 20))
                    SwipeActionBadgeView(action: session.swipeLeftAction, direction: .left)
                        .opacity(Double(progress))
                        .scaleEffect(reduceMotion ? 1.0 : (0.85 + 0.15 * progress))
                        .padding(.top, 40)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .accessibilityHidden(true)
                }
            }
        }
        #if os(iOS)
        // Recognize a pinch across the entire canvas, even when one finger
        // starts on an edge button or the preview source control.
        .overlay {
            if session.isBorderTapNavigationEnabled {
                FilmstripBorderTapOverlayView(
                    session: session,
                    zoneWidth: CullingLayoutCalculator.borderTapZoneWidth(for: containerSize.width),
                    isCompactHeight: verticalSizeClass == .compact
                )
            }
        }
        .overlayPreferenceValue(FilmstripZoomPercentKey.self) { percent in
            ViewerOverlay(item: item, session: session, zoomPercent: percent)
                .allowsHitTesting(!session.isPhotoFocusModeEnabled)
        }
        .modifier(PinchMidpointTracker(pinch: $pinch))
        #endif
        .contentShape(Rectangle())
        .simultaneousGesture(
            MagnifyGesture().simultaneously(with: DragGesture())
                .updating($isInteracting) { _, active, _ in active = true }
                .onChanged(interactionChanged)
                .onEnded(interactionEnded)
        )
        .onChange(of: isInteracting) { _, active in
            // SwiftUI skips onEnded if the system cancels a gesture.
            if !active { resetCancelledInteraction() }
        }
        .sensoryFeedback(.impact(flexibility: .rigid, intensity: 0.7), trigger: hasCrossedSwipeThreshold) { _, crossed in
            crossed
        }
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.65), trigger: hasCrossedPinchToGridThreshold) { _, crossed in
            crossed
        }
    }

    private func commitSwipe(_ direction: SwipeDirection) {
        if reduceMotion {
            swipeTranslation = 0
            session.executeSwipe(direction, for: item)
            return
        }
        isExecutingSwipeTransition = true
        let targetX = (direction == .right) ? (containerSize.width + 100) : (-containerSize.width - 100)
        withAnimation(.easeOut(duration: 0.2)) {
            swipeTranslation = targetX
        } completion: {
            swipeTranslation = 0
            isExecutingSwipeTransition = false
            session.executeSwipe(direction, for: item)
        }
    }

    private func commitNavigation(direction: BorderTapDirection) {
        let navigate: () -> Void = {
            switch direction {
            case .next:
                session.selectNextItem()
            case .previous:
                session.selectPreviousItem()
            }
        }

        if reduceMotion {
            swipeTranslation = 0
            navigate()
            return
        }

        isExecutingSwipeTransition = true
        let targetX = (direction == .next) ? -containerSize.width : containerSize.width
        withAnimation(.easeOut(duration: 0.2)) {
            swipeTranslation = targetX
        } completion: {
            swipeTranslation = 0
            isExecutingSwipeTransition = false
            navigate()
        }
    }

    private func resetSwipeTranslation() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.24)) {
            swipeTranslation = 0
            verticalDrag = 0
        }
    }
}

#if os(iOS)
/// Use the already-prefetched page while dragging. Do not start another
/// preview load, player, or RAW decode before selection commits.
private struct AdjacentPreview: View {
    let item: MediaItem
    let session: CullingSession

    var body: some View {
        if let image = session.inMemoryPreviewImage(for: item) ?? session.inMemoryThumbnailImage(for: item) {
            Image(decorative: image, scale: 1)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView()
        }
    }
}
#endif

private struct FilmstripPreviewAccessibilityActionsModifier: ViewModifier {
    let item: MediaItem
    let session: CullingSession

    func body(content: Content) -> some View {
        content
            .accessibilityAction(named: "Return to Grid") {
                session.setViewMode(.grid)
            }
            .modifier(OptionalAccessibilityActionModifier(
                isEnabled: session.canSelectNextItem,
                name: "Next Item",
                action: { session.selectNextItem() }
            ))
            .modifier(OptionalAccessibilityActionModifier(
                isEnabled: session.canSelectPreviousItem,
                name: "Previous Item",
                action: { session.selectPreviousItem() }
            ))
            .modifier(OptionalAccessibilityActionModifier(
                isEnabled: session.isSwipeModeEnabled,
                name: "Swipe Right: \(session.swipeRightAction.displayName)",
                action: { session.executeSwipe(.right, for: item) }
            ))
            .modifier(OptionalAccessibilityActionModifier(
                isEnabled: session.isSwipeModeEnabled,
                name: "Swipe Left: \(session.swipeLeftAction.displayName)",
                action: { session.executeSwipe(.left, for: item) }
            ))
    }
}

private struct OptionalAccessibilityActionModifier: ViewModifier {
    let isEnabled: Bool
    let name: String
    let action: () -> Void

    func body(content: Content) -> some View {
        if isEnabled {
            content.accessibilityAction(named: name, action)
        } else {
            content
        }
    }
}

// MARK: - Filmstrip Image Canvas View

struct FilmstripImageCanvasView: View {
    let item: MediaItem
    let session: CullingSession
    var onShowInfo: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.displayScale) private var displayScale
    private var zoomPreferences = FilmstripZoomPreferences()
    @State private var previewImage: DecodedImageCache.DisplayImage?
    @State private var zoomScale: CGFloat
    @State private var pinch: FilmstripPinch?
    @State private var panOffset: CGSize = .zero
    @State private var dragOffset: CGSize = .zero
    @State private var swipeTranslation: CGFloat = 0.0
    @State private var isLoading = false
    @State private var memoryPurgeGeneration = 0
    @State private var isCanvasVisible = false

    var currentZoomScale: CGFloat { zoomScale }

    /// Intentional one-time view-owned @State initialization from parent session.zoomLockState.
    /// Subsequent scale and anchor mutations are driven locally by canvas gestures and synced back.
    init(item: MediaItem, session: CullingSession, onShowInfo: @escaping () -> Void = {}) {
        self.item = item
        self.onShowInfo = onShowInfo
        self.session = session
        if let lock = session.zoomLockState, lock.scale > 1.0 {
            _zoomScale = State(initialValue: lock.scale)
        } else {
            _zoomScale = State(initialValue: 1.0)
        }
    }

    private var decodedImage: CGImage? {
        if (session.previewSource == .preferRAW || !item.isMediaPair),
           let fullRaw = session.inMemoryFullRAWImage(for: item) {
            return fullRaw
        }
        return previewImage?.image ?? session.inMemoryPreviewImage(for: item)
    }

    private func imageSize(for image: CGImage?) -> CGSize {
        if let image {
            return CGSize(width: image.width, height: image.height)
        }
        let ratio = session.thumbnailAspectRatio(for: item)
        return CGSize(width: max(1.0, ratio * 1000), height: 1000)
    }

    private func handleDoubleTap(at location: CGPoint, zoom: FilmstripZoom) {
        if zoomScale > 1.0 {
            let resetZoom = {
                zoomScale = 1.0
                panOffset = .zero
                dragOffset = .zero
            }
            if reduceMotion {
                resetZoom()
            } else {
                withAnimation(.easeInOut(duration: 0.25)) {
                    resetZoom()
                }
            }
            session.clearZoomLock()
        } else {
            let newScale = zoom.doubleTap
            guard newScale > 1 else { return }
            let anchor = CullingLayoutCalculator.normalizedAnchor(
                forTapLocation: location,
                inContainerSize: zoom.containerSize,
                imageSize: zoom.imageSize
            )
            let newOffset = zoom.panOffset(for: anchor, at: newScale)
            let applyZoom = {
                zoomScale = newScale
                panOffset = newOffset
                dragOffset = .zero
            }
            if reduceMotion {
                applyZoom()
            } else {
                withAnimation(.easeInOut(duration: 0.25)) {
                    applyZoom()
                }
            }
            session.setZoomLock(scale: newScale, normalizedAnchor: anchor)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let decoded = decodedImage
            let resolvedImage = decoded ?? session.inMemoryThumbnailImage(for: item, maxPixelSize: 360)
            let imageSize = imageSize(for: resolvedImage)
            let zoom = FilmstripZoom(
                imageSize: imageSize, containerSize: geo.size, displayScale: displayScale,
                isPlaceholder: decoded == nil, maximumPercent: zoomPreferences.maximumPercent
            )
            let effectiveScale = pinch?.scale(from: zoomScale, maximum: zoom.maximum, elastic: true) ?? zoomScale
            let isSwipeCullingActive = session.isSwipeModeEnabled && effectiveScale <= 1.0
            let isSwipeNavActive = !session.isSwipeModeEnabled && effectiveScale <= 1.0
            let basePan = CGSize(
                width: panOffset.width + dragOffset.width,
                height: panOffset.height + dragOffset.height
            )
            let currentPan = pinch?.panOffset(
                from: basePan, scale: zoomScale, to: effectiveScale, containerSize: geo.size, imageSize: imageSize
            ) ?? basePan
            let tiltAngle: Angle = (isSwipeCullingActive && !reduceMotion)
                ? Angle.degrees(Double(min(12.0, max(-12.0, swipeTranslation / 25.0))))
                : .zero

            previewContent(effectiveScale: effectiveScale, resolvedImage: resolvedImage, currentPan: currentPan, tiltAngle: tiltAngle, isSwipeOffsetActive: isSwipeCullingActive || isSwipeNavActive)
                .preference(
                    key: FilmstripZoomPercentKey.self,
                    value: zoomPreferences.showZoom && resolvedImage != nil ? zoom.percent(at: effectiveScale) : nil
                )
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .exclusively(before: TapGesture())
                        .onEnded { event in
                            switch event {
                            case .first(let tap):
                                handleDoubleTap(at: tap.location, zoom: zoom)
                            case .second:
                                #if os(iOS)
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                    session.isPhotoFocusModeEnabled.toggle()
                                }
                                #endif
                            }
                        }
                )
                .clipped()
                .contentShape(Rectangle())
                .modifier(
                    FilmstripImageAccessibilityModifier(
                        item: item,
                        session: session,
                        effectiveScale: effectiveScale,
                        zoomPercent: zoom.percent(at: effectiveScale),
                        onShowInfo: onShowInfo,
                        onToggleZoom: {
                            handleDoubleTap(at: CGPoint(x: geo.size.width / 2, y: geo.size.height / 2), zoom: zoom)
                        }
                    )
                )
                .modifier(
                    FilmstripSwipePinchModifier(
                        item: item,
                        session: session,
                        containerSize: geo.size,
                        currentZoom: zoomScale,
                        effectiveScale: effectiveScale,
                        allowBottomTransportClearance: false,
                        swipeTranslation: $swipeTranslation,
                        pinch: $pinch,
                        onShowInfo: onShowInfo,
                        onZoomPanChanged: { dragOffset = $0 },
                        onZoomPanEnded: { handleZoomPanEnded($0, zoom: zoom) },
                        onPinchZoomEnded: { handlePinchZoomEnded($0, initialPan: basePan, zoom: zoom) }
                    )
                )
                .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.6), trigger: zoomScale > 1.0)
                .onChange(of: zoom, initial: true) { _, geometry in
                    guard let lock = session.zoomLockState, geometry.containerSize.width > 0,
                          geometry.containerSize.height > 0 else { return }
                    // Temporary thumbnails must not shrink an inherited zoom.
                    // Reproject the focus even when Full RAW increases resolution.
                    if !geometry.isPlaceholder {
                        zoomScale = min(zoomScale, geometry.maximum)
                    }
                    panOffset = geometry.panOffset(for: lock.normalizedAnchor, at: zoomScale)
                }
                .onChange(of: session.zoomLockState) { _, newValue in
                    if newValue == nil && (zoomScale > 1.0 || panOffset != .zero || dragOffset != .zero) {
                        let resetZoom = {
                            zoomScale = 1.0
                            panOffset = .zero
                            dragOffset = .zero
                        }
                        if reduceMotion {
                            resetZoom()
                        } else {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                resetZoom()
                            }
                        }
                    }
                }
                .onAppear {
                    isCanvasVisible = true
                }
                .onDisappear {
                    isCanvasVisible = false
                    previewImage = nil
                }
                .modifier(
                    TransientImageLifecycleModifier(
                        isVisible: isCanvasVisible,
                        isLoading: isLoading,
                        hasImage: previewImage != nil,
                        onClear: { previewImage = nil },
                        onReload: { memoryPurgeGeneration &+= 1 }
                    )
                )
                .task(id: "\(item.id)-\(session.previewRepresentation(for: item))-\(session.cacheGeneration)-\(memoryPurgeGeneration)") {
                    await loadPreviewTask()
                }
        }
    }

    @ViewBuilder
    private func previewContent(
        effectiveScale: CGFloat,
        resolvedImage: CGImage?,
        currentPan: CGSize,
        tiltAngle: Angle,
        isSwipeOffsetActive: Bool
    ) -> some View {
        ZStack {
            Color.clear

            if let cgImage = resolvedImage {
                Image(cgImage, scale: 1.0, orientation: .up, label: Text(item.displayFileName))
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(effectiveScale)
                    .offset(
                        x: currentPan.width + (isSwipeOffsetActive ? swipeTranslation : 0),
                        y: currentPan.height
                    )
                    .rotationEffect(tiltAngle)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isLoading {
                ProgressView()
                    .tint(.white)
            }
        }
    }

    private func handleZoomPanEnded(_ translation: CGSize, zoom: FilmstripZoom) {
        let newOffset = CGSize(
            width: panOffset.width + translation.width,
            height: panOffset.height + translation.height
        )
        panOffset = zoom.clampedPan(newOffset, at: zoomScale)
        dragOffset = .zero
        session.setZoomLock(scale: zoomScale, normalizedAnchor: zoom.anchor(for: panOffset, at: zoomScale))
    }

    private func handlePinchZoomEnded(_ value: FilmstripPinch, initialPan: CGSize, zoom: FilmstripZoom) {
        let targetScale = max(1, value.scale(from: zoomScale, maximum: zoom.maximum))
        let targetPan = value.panOffset(
            from: initialPan, scale: zoomScale, to: targetScale, containerSize: zoom.containerSize, imageSize: zoom.imageSize
        )
        let bounce = !reduceMotion && value.scale(from: zoomScale, maximum: zoom.maximum, elastic: true) != targetScale
        withAnimation(bounce ? .spring(response: 0.3, dampingFraction: 0.8) : nil) {
            zoomScale = targetScale
            panOffset = targetPan
            dragOffset = .zero
            pinch = nil
        }
        if targetScale == 1 {
            session.clearZoomLock()
        } else {
            session.setZoomLock(scale: targetScale, normalizedAnchor: zoom.anchor(for: targetPan, at: targetScale))
        }
    }

    private func loadPreviewTask() async {
        if session.previewRepresentation(for: item) == .fullRAW,
           let image = session.inMemoryFullRAWImage(for: item) {
            session.holdFullRAWForDisplay(image, for: item)
            previewImage = nil
            return
        }
        let cache = session.imageCache
        if let inMemory = session.inMemoryPreviewImage(for: item) {
            previewImage = cache.holdForDisplay(inMemory)
            return
        }
        previewImage = nil
        isLoading = true
        defer { isLoading = false }
        let decoded = await session.loadPreviewImage(for: item)
        if !Task.isCancelled {
            previewImage = decoded.map(cache.holdForDisplay)
        }
    }
}

private struct FilmstripImageAccessibilityModifier: ViewModifier {
    let item: MediaItem
    let session: CullingSession
    let effectiveScale: CGFloat
    let zoomPercent: Int
    let onShowInfo: () -> Void
    let onToggleZoom: () -> Void

    func body(content: Content) -> some View {
        let repTitle = session.previewRepresentation(for: item).titleText
        let curation = session.curationMetadata(for: item)
        let syncState = session.syncState(for: item)
        let curationSummary = item.accessibilitySummary(curation: curation, syncState: syncState)

        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(item.displayFileName), \(repTitle)")
            .accessibilityIdentifier("PhotoCanvas")
            .accessibilityValue("Zoom \(zoomPercent) percent, \(curationSummary)")
            #if os(iOS)
            .accessibilityHint("Toggles photo controls. Use actions to zoom, view information, or return to the grid.")
            .accessibilityAction(named: "Info", onShowInfo)
            .accessibilityAction(.escape) {
                if session.isPhotoFocusModeEnabled {
                    session.isPhotoFocusModeEnabled = false
                } else {
                    session.setViewMode(.grid)
                }
            }
            #else
            .accessibilityHint(
                session.isSwipeModeEnabled
                    ? "Swipe left or right to curate, double-tap to zoom, or pinch to return to grid"
                    : "Double-tap to zoom, or pinch to return to grid"
            )
            #endif
            .accessibilityAction(named: effectiveScale > 1.0 ? "Reset Zoom" : "Zoom In", onToggleZoom)
            #if os(iOS)
            .accessibilityAction {
                session.isPhotoFocusModeEnabled.toggle()
            }
            .accessibilityAction(named: session.isPhotoFocusModeEnabled ? "Show Controls" : "Hide Controls") {
                session.isPhotoFocusModeEnabled.toggle()
            }
            #endif
            .modifier(FilmstripPreviewAccessibilityActionsModifier(item: item, session: session))
    }
}

// MARK: - Filmstrip Video Canvas View

struct FilmstripVideoCanvasView: View {
    let url: URL
    let item: MediaItem
    let session: CullingSession
    var onShowInfo: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @State private var player: AVPlayer?
    @State private var swipeTranslation: CGFloat = 0.0
    @State private var pinch: FilmstripPinch?

    var body: some View {
        GeometryReader { geo in
            let isSwipeCullingActive = session.isSwipeModeEnabled
            let isSwipeNavActive = !session.isSwipeModeEnabled
            let tiltAngle: Angle = (isSwipeCullingActive && !reduceMotion)
                ? Angle.degrees(Double(min(12.0, max(-12.0, swipeTranslation / 25.0))))
                : .zero

            Group {
                if let player {
                    VideoPlayer(player: player)
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
            .scaleEffect(min(1.0, max(0.75, pinch?.magnification ?? 1)))
            .offset(x: (isSwipeCullingActive || isSwipeNavActive) ? swipeTranslation : 0)
            .rotationEffect(tiltAngle)
            .modifier(FilmstripVideoAccessibilityModifier(item: item, session: session))
            .modifier(FilmstripPreviewAccessibilityActionsModifier(item: item, session: session))
            .modifier(
                FilmstripSwipePinchModifier(
                    item: item,
                    session: session,
                    containerSize: geo.size,
                    currentZoom: 1.0,
                    effectiveScale: 1.0,
                    allowBottomTransportClearance: true,
                    swipeTranslation: $swipeTranslation,
                    pinch: $pinch,
                    onShowInfo: onShowInfo
                )
            )
            .onAppear {
                player = AVPlayer(url: url)
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background {
                    player?.pause()
                }
            }
            .onDisappear {
                player?.pause()
                player?.replaceCurrentItem(with: nil)
                player = nil
            }
        }
    }
}

private struct FilmstripVideoAccessibilityModifier: ViewModifier {
    let item: MediaItem
    let session: CullingSession

    func body(content: Content) -> some View {
        let curation = session.curationMetadata(for: item)
        let syncState = session.syncState(for: item)
        let summary = item.accessibilitySummary(curation: curation, syncState: syncState)

        content
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(item.displayFileName), Video")
            .accessibilityValue(summary)
    }
}

// MARK: - Filmstrip Thumbnail Cell

struct FilmstripThumbnailCell: View, Equatable {
    let item: MediaItem
    let curation: CurationMetadata
    let syncState: SyncState
    let isSelected: Bool
    var dockPosition: FilmstripDockPosition = .bottom
    var previewSource: PreviewSource = .preferRaster
    var cacheGeneration: Int = 0
    var aspectRatio: CGFloat? = nil
    var needsHydration: Bool? = nil
    var onSelect: (() -> Void)? = nil
    var cachedThumbnailProvider: (() -> CGImage?)? = nil
    var loadThumbnail: (() async -> CGImage?)? = nil
    var onThumbnailLoaded: ((CGImage) -> Void)? = nil
    var hydrateMetadata: (() async -> Void)? = nil

    @Environment(\.decodedImageCache) private var imageCache
    @State private var thumbnail: DecodedImageCache.DisplayImage?
    @State private var memoryPurgeGeneration = 0
    @State private var isCellVisible = false
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var thumbnailTaskKey: String {
        "\(item.id)-\(previewSource.rawValue)-\(cacheGeneration)"
    }

    private var thumbnailLoadTaskID: String {
        "\(thumbnailTaskKey)-\(memoryPurgeGeneration)"
    }

    private var displayedImage: CGImage? {
        thumbnail?.image
    }

    private var shouldHydrate: Bool {
        needsHydration ?? (syncState == .loading)
    }

    private var thumbnailSize: CGSize {
        CullingLayoutCalculator.filmstripThumbnailSize(
            aspectRatio: aspectRatio,
            displayedThumbnail: displayedImage,
            dockPosition: dockPosition,
            mediaKind: item.kind
        )
    }

    private var neutralMattingColor: Color {
        #if canImport(AppKit)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.secondary.opacity(0.15)
        #endif
    }

    var body: some View {
        Button(action: {
            onSelect?()
        }) {
            #if os(iOS)
            FilmstripScrubberThumbnail(
                item: item, curation: curation, syncState: syncState,
                isSelected: isSelected, position: dockPosition, image: displayedImage
            )
            #else
            let size = thumbnailSize
            let isCompact = size.width < 70
            VStack(spacing: 4) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(neutralMattingColor)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)
                        )

                    if let cgImage = displayedImage {
                        Image(decorative: cgImage, scale: 1.0, orientation: .up)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Image(systemName: item.kind == .video ? "film" : "photo")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    // Color label indicator: A sleek vertical accent stripe on the left edge (plus monogram when Differentiate Without Color is enabled)
                    if curation.colorLabel != .none {
                        HStack(spacing: 3) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(curation.colorLabel.displayColor)
                                .frame(width: 4)
                                .padding(.vertical, 6)
                                .padding(.leading, 3.5)

                            if differentiateWithoutColor {
                                Text(curation.colorLabel.shortBadgeText)
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(curation.colorLabel == .yellow ? .black : .white)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(curation.colorLabel.displayColor, in: Capsule())
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(.black.opacity(0.3), lineWidth: 0.5)
                                    )
                            }

                            Spacer()
                        }
                    }

                    // Rating & Flag overlays
                    VStack {
                        // Top row: format and sync badges with 3pt spacing and corner offsets
                        HStack(spacing: 3) {
                            if item.isMediaPair {
                                Text(item.badgeText)
                                    .font(.caption2.weight(.bold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.55)
                                    .allowsTightening(true)
                                    .padding(.horizontal, isCompact ? 3 : 4)
                                    .padding(.vertical, 2)
                                    .background(.black.opacity(0.8), in: Capsule())
                                    .foregroundStyle(.yellow)
                            } else if item.kind == .video {
                                Image(systemName: "video.fill")
                                    .font(.caption2)
                                    .padding(3)
                                    .background(.black.opacity(0.8), in: Circle())
                                    .foregroundStyle(.white)
                            }

                            Spacer()

                            thumbnailSyncBadge
                        }
                        .padding(.top, 3)
                        .padding(.leading, (curation.colorLabel != .none) ? (isCompact ? 7 : 8) : 3)
                        .padding(.trailing, 3)

                        Spacer()

                        // Bottom row: star rating pill and pick flag circle with compact adjustments
                        HStack(spacing: isCompact ? 1 : 2) {
                            if curation.starRating > 0 {
                                HStack(spacing: 1) {
                                    Image(systemName: "star.fill")
                                        .font(.caption2)
                                        .foregroundStyle(.yellow)
                                    Text("\(curation.starRating.value)")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.white)
                                }
                                .padding(.horizontal, isCompact ? 2.5 : 4)
                                .padding(.vertical, 2)
                                .background(.black.opacity(0.8), in: Capsule())
                            }

                            Spacer()

                            switch curation.pickFlag {
                            case .picked:
                                Image(systemName: "flag.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                                    .padding(isCompact ? 2 : 3)
                                    .background(.black.opacity(0.8), in: Circle())
                            case .rejected:
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.red)
                                    .padding(isCompact ? 2 : 3)
                                    .background(.black.opacity(0.8), in: Circle())
                            case .unflagged:
                                EmptyView()
                            }
                        }
                        .padding(.bottom, 3)
                        .padding(.horizontal, (curation.colorLabel != .none) ? (isCompact ? 8 : 9) : (isCompact ? 3 : 4))
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 2.5)
                )

                Text(item.baseName)
                    .font(.caption.weight(isSelected ? .bold : .regular))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    .frame(width: max(size.width, 64))
            }
            .contentShape(Rectangle())
            #endif
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(item.accessibilitySummary(curation: curation, syncState: syncState))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .task(id: thumbnailLoadTaskID) {
            if let cached = cachedThumbnailProvider?() {
                thumbnail = imageCache.holdForDisplay(cached)
                if aspectRatio == nil {
                    onThumbnailLoaded?(cached)
                }
                return
            }
            thumbnail = nil
            guard let loadThumbnail else { return }
            if let decoded = await loadThumbnail() {
                if !Task.isCancelled {
                    thumbnail = imageCache.holdForDisplay(decoded)
                    onThumbnailLoaded?(decoded)
                }
            } else {
                if !Task.isCancelled {
                    thumbnail = nil
                }
            }
        }
        .task(id: shouldHydrate) {
            if shouldHydrate {
                await hydrateMetadata?()
            }
        }
        .onAppear {
            isCellVisible = true
            if thumbnail == nil, let cached = cachedThumbnailProvider?() {
                thumbnail = imageCache.holdForDisplay(cached)
            }
        }
        .onDisappear {
            isCellVisible = false
            thumbnail = nil
        }
        .modifier(
            TransientImageLifecycleModifier(
                isVisible: isCellVisible,
                isLoading: false,
                hasImage: thumbnail != nil,
                onClear: { thumbnail = nil },
                onReload: { memoryPurgeGeneration &+= 1 }
            )
        )
    }

    @ViewBuilder
    private var thumbnailSyncBadge: some View {
        switch syncState {
        case .synced:
            EmptyView()
        case .pendingWrite:
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.caption2)
                .foregroundStyle(.orange)
                .padding(3)
                .background(.black.opacity(0.8), in: Circle())
        case .conflicted:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2)
                .foregroundStyle(.orange)
                .padding(3)
                .background(.black.opacity(0.8), in: Circle())
        case .loading:
            ProgressView()
                .controlSize(.mini)
                .padding(3)
                .background(.black.opacity(0.7), in: Circle())
        case .syncError:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption2)
                .foregroundStyle(.red)
                .padding(3)
                .background(.black.opacity(0.8), in: Circle())
        }
    }
}

extension FilmstripThumbnailCell {
    static func == (lhs: FilmstripThumbnailCell, rhs: FilmstripThumbnailCell) -> Bool {
        lhs.item == rhs.item &&
        lhs.curation == rhs.curation &&
        lhs.syncState == rhs.syncState &&
        lhs.isSelected == rhs.isSelected &&
        lhs.dockPosition == rhs.dockPosition &&
        lhs.previewSource == rhs.previewSource &&
        lhs.cacheGeneration == rhs.cacheGeneration &&
        lhs.aspectRatio == rhs.aspectRatio &&
        lhs.needsHydration == rhs.needsHydration
    }
}
