import SwiftUI

struct FilterCriteriaBarView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ScaledMetric(relativeTo: .caption) private var rowSpacing: CGFloat = 6
    let session: CullingSession
    var libraryWidth: CGFloat = 0

    var body: some View {
        #if os(iOS)
        Menu {
            Section {
                Menu("Sort By", systemImage: "arrow.up.arrow.down") {
                    sortOptions
                        .pickerStyle(.inline)
                }
                if session.viewMode == .grid {
                    Menu("View Options", systemImage: "square.grid.3x3") {
                        LibraryGridOptions(width: libraryWidth)
                    }
                }
            }
            Section("Filter By") {
                allFiltersContent
            }
        } label: {
            Label("Sort and Filter", systemImage: session.filterCriteria.isActive
                ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
        }
        .accessibilityIdentifier("LibraryFilters")
        .accessibilityValue("\(session.filterCriteria.activeFilterCount) active. Sorted by \(session.sortOption.field.displayName), \(session.sortOption.order.displayName).")
        #else
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                filterRow(searchWidth: 160) { fullBarContent }
                filterRow(searchWidth: 130) { mediumBarContent }
                filterRow(searchWidth: compactSearchWidth) { compactBarContent }

                stackedBarContent
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Filter and Sort Controls")
            .padding(.horizontal, horizontalSizeClass == .compact ? 12 : 16)
            .padding(.vertical, verticalSizeClass == .compact ? 3 : 8)
            .background(.bar)

            Divider()
        }
        #endif
    }

    // MARK: - Layout Tiers

    private var compactSearchWidth: CGFloat {
        #if os(macOS)
        130
        #else
        horizontalSizeClass == .compact ? 96 : 160
        #endif
    }

    private var stackedBarContent: some View {
        VStack(spacing: rowSpacing) {
            FilterSearchFieldView(session: session)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    compactBarContent
                    Spacer(minLength: 0)
                    sortMenu
                }
                VStack(spacing: rowSpacing) {
                    allFiltersMenu
                    if session.filterCriteria.isActive {
                        resetButton(showCount: false)
                    }
                    sortMenu
                }
            }
            MetadataIndexingIndicatorView(session: session)
        }
    }

    private func filterRow<Controls: View>(
        searchWidth: CGFloat,
        @ViewBuilder controls: () -> Controls
    ) -> some View {
        HStack(spacing: 8) {
            FilterSearchFieldView(session: session)
                .frame(width: searchWidth)
            controls()
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
            MetadataIndexingIndicatorView(session: session)
            sortMenu
                .fixedSize()
        }
    }

    private var fullBarContent: some View {
        HStack(spacing: 8) {
            Divider()
                .frame(height: 18)

            ratingAndPickMenu
            colorLabelMenu
            CameraModelFilterMenu(session: session)
            LensModelFilterMenu(session: session)
            mediaTypeMenu
            syncStateMenu

            if session.filterCriteria.isActive {
                Divider()
                    .frame(height: 18)
                resetButton(showCount: true)
            }
        }
    }

    private var mediumBarContent: some View {
        HStack(spacing: 8) {
            Divider()
                .frame(height: 18)

            ratingAndPickMenu
            colorLabelMenu
            overflowMetadataMenu

            if session.filterCriteria.isActive {
                Divider()
                    .frame(height: 18)
                resetButton(showCount: true)
            }
        }
    }

    private var compactBarContent: some View {
        HStack(spacing: 8) {
            allFiltersMenu

            if session.filterCriteria.isActive {
                resetButton(showCount: false)
            }
        }
    }

    // MARK: - Rating & Pick Menu

    private var ratingAndPickMenu: some View {
        let isRatingActive = session.filterCriteria.isStarRatingActive
        let isPickActive = session.filterCriteria.isPickFlagActive
        let isActive = isRatingActive || isPickActive

        return Menu {
            ratingAndPickMenuContent
        } label: {
            FilterPillLabel(
                systemImage: isActive ? "star.fill" : "star",
                iconColor: isActive ? .yellow : .secondary,
                title: ratingAndPickTitle,
                isActive: isActive
            )
        }
        .modifier(FilterMenuStyleModifier(isActive: isActive, activeTint: .yellow))
        .accessibilityLabel("Rating and Pick Filter")
        .accessibilityValue(isActive ? ratingAndPickTitle : "All")
        .accessibilityHint("Filters items by star rating or pick flag")
    }

    @ViewBuilder
    private var ratingAndPickMenuContent: some View {
        let isRatingActive = session.filterCriteria.isStarRatingActive
        let isPickActive = session.filterCriteria.isPickFlagActive
        let isActive = isRatingActive || isPickActive

        let currentMode = session.filterCriteria.starRatingFilter?.mode ?? .exact
        Section("Rating Filter Mode") {
            Picker("Rating Filter Mode", selection: Binding(
                get: { currentMode },
                set: { newMode in
                    var filter = session.filterCriteria.starRatingFilter ?? StarRatingFilter(mode: newMode, minimumRating: 1)
                    filter.mode = newMode
                    session.filterCriteria.starRatingFilter = filter
                }
            )) {
                ForEach(StarRatingFilterMode.allCases, id: \.self) { mode in
                    Text(mode == .minimum ? "Minimum (≥)" : "Exact Rating").tag(mode)
                }
            }
            .pickerStyle(.inline)
        }

        if currentMode == .minimum {
            Section("Minimum Star Rating (≥)") {
                ForEach([1, 2, 3, 4, 5], id: \.self) { minVal in
                    let isSelected = session.filterCriteria.starRatingFilter?.minimumRating == minVal && isRatingActive
                    Toggle(
                        "≥ \(minVal) Star\(minVal == 1 ? "" : "s")",
                        isOn: Binding(
                            get: { isSelected },
                            set: { selected in
                                if selected {
                                    session.filterCriteria.starRatingFilter = .minimum(minVal)
                                } else {
                                    session.filterCriteria.starRatingFilter = nil
                                }
                            }
                        )
                    )
                }
            }
        } else {
            Section("Exact Star Ratings") {
                ForEach([5, 4, 3, 2, 1, 0], id: \.self) { ratingVal in
                    let exactRatings = session.filterCriteria.starRatingFilter?.exactRatings ?? []
                    let isSelected = exactRatings.contains(ratingVal)
                    let labelText = ratingVal == 0 ? "0 Stars (Unrated)" : "\(ratingVal) Star\(ratingVal == 1 ? "" : "s")"
                    Toggle(
                        labelText,
                        isOn: Binding(
                            get: { isSelected },
                            set: { selected in
                                var filter = session.filterCriteria.starRatingFilter ?? StarRatingFilter(mode: .exact)
                                filter.mode = .exact
                                if selected {
                                    filter.exactRatings.insert(ratingVal)
                                } else {
                                    filter.exactRatings.remove(ratingVal)
                                }
                                session.filterCriteria.starRatingFilter = filter.exactRatings.isEmpty ? nil : filter
                            }
                        )
                    )
                }
            }
        }

        Section("Pick Flags") {
            ForEach(PickFlag.allCases, id: \.self) { flag in
                let isSelected = session.filterCriteria.pickFlags.contains(flag)
                Toggle(
                    flag.displayName,
                    isOn: Binding(
                        get: { isSelected },
                        set: { selected in
                            if selected {
                                session.filterCriteria.pickFlags.insert(flag)
                            } else {
                                session.filterCriteria.pickFlags.remove(flag)
                            }
                        }
                    )
                )
            }
        }

        if isActive {
            Section {
                Button {
                    session.filterCriteria.starRatingFilter = nil
                    session.filterCriteria.pickFlags.removeAll()
                } label: {
                    Label("Clear Rating & Pick Filters", systemImage: "xmark")
                }
            }
        }
    }

    private var ratingAndPickTitle: String {
        var parts: [String] = []
        if let ratingFilter = session.filterCriteria.starRatingFilter, session.filterCriteria.isStarRatingActive {
            switch ratingFilter.mode {
            case .minimum:
                parts.append("≥\(ratingFilter.minimumRating)★")
            case .exact:
                let sorted = ratingFilter.exactRatings.sorted()
                parts.append(sorted.map { "\($0)★" }.joined(separator: ","))
            }
        }
        if !session.filterCriteria.pickFlags.isEmpty {
            let names = session.filterCriteria.pickFlags.map(\.displayName).sorted()
            parts.append(names.joined(separator: ","))
        }
        return parts.isEmpty ? "Rating / Pick" : parts.joined(separator: " • ")
    }

    // MARK: - Color Label Menu

    private var colorLabelMenu: some View {
        let isActive = session.filterCriteria.isColorLabelActive
        let title = isActive
            ? "\(session.filterCriteria.colorLabels.count) Color\(session.filterCriteria.colorLabels.count == 1 ? "" : "s")"
            : "Color"

        return Menu {
            colorLabelMenuContent
        } label: {
            FilterPillLabel(
                systemImage: "tag.fill",
                iconColor: isActive ? Color.accentColor : .secondary,
                title: title,
                isActive: isActive
            )
        }
        .modifier(FilterMenuStyleModifier(isActive: isActive))
        .accessibilityLabel("Color Label Filter")
        .accessibilityValue(
            isActive
                ? session.filterCriteria.colorLabels.map(\.displayName).sorted().joined(separator: ", ")
                : "All"
        )
        .accessibilityHint("Filters items by color label")
    }

    @ViewBuilder
    private var colorLabelMenuContent: some View {
        let isActive = session.filterCriteria.isColorLabelActive

        Section("Color Labels") {
            ForEach(ColorLabel.allCases, id: \.self) { label in
                let isSelected = session.filterCriteria.colorLabels.contains(label)
                Toggle(
                    label.displayName,
                    isOn: Binding(
                        get: { isSelected },
                        set: { selected in
                            if selected {
                                session.filterCriteria.colorLabels.insert(label)
                            } else {
                                session.filterCriteria.colorLabels.remove(label)
                            }
                        }
                    )
                )
            }
        }

        if isActive {
            Section {
                Button {
                    session.filterCriteria.colorLabels.removeAll()
                } label: {
                    Label("Clear Color Labels", systemImage: "xmark")
                }
            }
        }
    }

    // MARK: - Media Type Menu

    private var mediaTypeMenu: some View {
        let isActive = session.filterCriteria.isMediaTypeActive
        let title = isActive
            ? "\(session.filterCriteria.mediaTypes.count) Type\(session.filterCriteria.mediaTypes.count == 1 ? "" : "s")"
            : "Type"

        return Menu {
            mediaTypeMenuContent
        } label: {
            FilterPillLabel(
                systemImage: "photo.stack",
                iconColor: isActive ? Color.accentColor : .secondary,
                title: title,
                isActive: isActive
            )
        }
        .modifier(FilterMenuStyleModifier(isActive: isActive))
        .accessibilityLabel("Media Type Filter")
        .accessibilityValue(
            isActive
                ? session.filterCriteria.mediaTypes.map(\.displayName).sorted().joined(separator: ", ")
                : "All"
        )
        .accessibilityHint("Filters items by media type")
    }

    @ViewBuilder
    private var mediaTypeMenuContent: some View {
        let isActive = session.filterCriteria.isMediaTypeActive

        Section("Media Types") {
            ForEach(MediaTypeFilter.allCases, id: \.self) { type in
                let isSelected = session.filterCriteria.mediaTypes.contains(type)
                Toggle(
                    type.displayName,
                    isOn: Binding(
                        get: { isSelected },
                        set: { selected in
                            if selected {
                                session.filterCriteria.mediaTypes.insert(type)
                            } else {
                                session.filterCriteria.mediaTypes.remove(type)
                            }
                        }
                    )
                )
            }
        }

        if isActive {
            Section {
                Button {
                    session.filterCriteria.mediaTypes.removeAll()
                } label: {
                    Label("Clear Media Type Filters", systemImage: "xmark")
                }
            }
        }
    }

    // MARK: - Sync State Menu

    private var syncStateMenu: some View {
        let isActive = session.filterCriteria.isSyncStateActive
        let title = isActive
            ? "\(session.filterCriteria.syncStates.count) State\(session.filterCriteria.syncStates.count == 1 ? "" : "s")"
            : "Sync"

        return Menu {
            syncStateMenuContent
        } label: {
            FilterPillLabel(
                systemImage: "arrow.triangle.2.circlepath",
                iconColor: isActive ? Color.accentColor : .secondary,
                title: title,
                isActive: isActive
            )
        }
        .modifier(FilterMenuStyleModifier(isActive: isActive))
        .accessibilityLabel("Sync Status Filter")
        .accessibilityValue(
            isActive
                ? session.filterCriteria.syncStates.map(\.displayName).sorted().joined(separator: ", ")
                : "All"
        )
        .accessibilityHint("Filters items by sync status")
    }

    @ViewBuilder
    private var syncStateMenuContent: some View {
        let isActive = session.filterCriteria.isSyncStateActive

        Section("Sync Status") {
            ForEach([SyncState.synced, .pendingWrite, .conflicted, .syncError], id: \.self) { state in
                let isSelected = session.filterCriteria.syncStates.contains(state)
                Toggle(
                    state.displayName,
                    isOn: Binding(
                        get: { isSelected },
                        set: { selected in
                            if selected {
                                session.filterCriteria.syncStates.insert(state)
                            } else {
                                session.filterCriteria.syncStates.remove(state)
                            }
                        }
                    )
                )
            }
        }

        if isActive {
            Section {
                Button {
                    session.filterCriteria.syncStates.removeAll()
                } label: {
                    Label("Clear Sync Status Filters", systemImage: "xmark")
                }
            }
        }
    }

    // MARK: - Overflow Metadata Menu (Tier 2)

    private var overflowMetadataMenu: some View {
        let isCameraActive = session.filterCriteria.isCameraModelActive
        let isLensActive = session.filterCriteria.isLensModelActive
        let isTypeActive = session.filterCriteria.isMediaTypeActive
        let isSyncActive = session.filterCriteria.isSyncStateActive
        let activeCount = (isCameraActive ? 1 : 0) + (isLensActive ? 1 : 0) + (isTypeActive ? 1 : 0) + (isSyncActive ? 1 : 0)
        let isActive = activeCount > 0

        return Menu {
            Menu {
                CameraModelFilterMenuContent(session: session)
            } label: {
                Label(isCameraActive ? "Camera (\(session.filterCriteria.cameraModels.count))" : "Camera", systemImage: "camera")
            }

            Menu {
                LensModelFilterMenuContent(session: session)
            } label: {
                Label(isLensActive ? "Lens (\(session.filterCriteria.lensModels.count))" : "Lens", systemImage: "circle.circle")
            }

            Menu {
                mediaTypeMenuContent
            } label: {
                Label(isTypeActive ? "Type (\(session.filterCriteria.mediaTypes.count))" : "Media Type", systemImage: "photo.stack")
            }

            Menu {
                syncStateMenuContent
            } label: {
                Label(isSyncActive ? "Sync (\(session.filterCriteria.syncStates.count))" : "Sync Status", systemImage: "arrow.triangle.2.circlepath")
            }

            if isActive {
                Divider()
                Button {
                    session.filterCriteria.cameraModels.removeAll()
                    session.filterCriteria.lensModels.removeAll()
                    session.filterCriteria.mediaTypes.removeAll()
                    session.filterCriteria.syncStates.removeAll()
                } label: {
                    Label("Clear Metadata Filters", systemImage: "xmark")
                }
            }
        } label: {
            FilterPillLabel(
                systemImage: "slider.horizontal.3",
                iconColor: isActive ? Color.accentColor : .secondary,
                title: isActive ? "Metadata (\(activeCount))" : "Metadata",
                isActive: isActive
            )
        }
        .modifier(FilterMenuStyleModifier(isActive: isActive))
        .accessibilityLabel("Metadata Filters")
        .accessibilityValue(isActive ? "\(activeCount) active" : "All")
        .accessibilityHint("Filters items by camera, lens, media type, or sync status")
    }

    // MARK: - All Filters Menu (Tier 3 Compact)

    private var allFiltersMenu: some View {
        let isActive = session.filterCriteria.isActive

        return Menu {
            allFiltersContent
        } label: {
            FilterPillLabel(
                systemImage: "line.3.horizontal.decrease",
                iconColor: isActive ? Color.accentColor : .secondary,
                title: isActive ? "Filters (\(session.filterCriteria.activeFilterCount))" : "Filters",
                isActive: isActive
            )
        }
        .modifier(FilterMenuStyleModifier(isActive: isActive))
        .accessibilityLabel("All Filters")
        .accessibilityValue(isActive ? "\(session.filterCriteria.activeFilterCount) active" : "None")
        .accessibilityHint("Opens all filter options")
    }

    @ViewBuilder
    private var allFiltersContent: some View {
        Menu {
            ratingAndPickMenuContent
        } label: {
            Label(session.filterCriteria.isStarRatingActive || session.filterCriteria.isPickFlagActive ? "Rating & Pick (\(ratingAndPickTitle))" : "Rating & Pick", systemImage: "star")
        }

        Menu {
            colorLabelMenuContent
        } label: {
            Label(session.filterCriteria.isColorLabelActive ? "Color (\(session.filterCriteria.colorLabels.count))" : "Color", systemImage: "tag")
        }

        Menu {
            CameraModelFilterMenuContent(session: session)
        } label: {
            Label(session.filterCriteria.isCameraModelActive ? "Camera (\(session.filterCriteria.cameraModels.count))" : "Camera", systemImage: "camera")
        }

        Menu {
            LensModelFilterMenuContent(session: session)
        } label: {
            Label(session.filterCriteria.isLensModelActive ? "Lens (\(session.filterCriteria.lensModels.count))" : "Lens", systemImage: "circle.circle")
        }

        Menu {
            mediaTypeMenuContent
        } label: {
            Label(session.filterCriteria.isMediaTypeActive ? "Type (\(session.filterCriteria.mediaTypes.count))" : "Media Type", systemImage: "photo.stack")
        }

        Menu {
            syncStateMenuContent
        } label: {
            Label(session.filterCriteria.isSyncStateActive ? "Sync (\(session.filterCriteria.syncStates.count))" : "Sync Status", systemImage: "arrow.triangle.2.circlepath")
        }

        if session.filterCriteria.isActive {
            Divider()
            Button {
                session.resetFilters()
            } label: {
                Label("Reset All Filters", systemImage: "xmark")
            }
        }
    }

    // MARK: - Reset Filters

    private func resetButton(showCount: Bool) -> some View {
        let count = session.filterCriteria.activeFilterCount
        let title: LocalizedStringKey = showCount ? "Reset (\(count))" : "Reset"
        return Button(action: session.resetFilters) {
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                #endif
        }
        #if os(macOS)
        .buttonStyle(.bordered)
        .controlSize(.small)
        #else
        .buttonStyle(.borderless)
        #endif
        .accessibilityLabel("Reset Filters")
        .accessibilityValue("\(count) active")
        .help("Clear all active filters")
    }

    // MARK: - Sort Menu

    private var compactSortTitle: String {
        let shortField: String
        switch session.sortOption.field {
        case .fileName:
            shortField = "Name"
        case .captureDate:
            shortField = "Date"
        case .starRating:
            shortField = "Rating"
        }
        let arrow = session.sortOption.order == .ascending ? "↑" : "↓"
        return "\(shortField) \(arrow)"
    }

    @ViewBuilder
    private var sortOptions: some View {
        Picker("Sort Field", selection: Binding(
            get: { session.sortOption.field },
            set: { session.setSortField($0) }
        )) {
            ForEach(SortField.allCases, id: \.self) { field in
                Text(field.displayName).tag(field)
            }
        }

        Picker("Sort Direction", selection: Binding(
            get: { session.sortOption.order },
            set: { session.setSortOrder($0) }
        )) {
            ForEach(SortOrder.allCases, id: \.self) { order in
                Text(order.displayName).tag(order)
            }
        }
    }

    private var sortMenu: some View {
        Menu {
            sortOptions
        } label: {
            FilterPillLabel(
                systemImage: horizontalSizeClass == .compact ? nil : "arrow.up.arrow.down",
                iconColor: .secondary,
                title: horizontalSizeClass == .compact
                    ? compactSortTitle
                    : "\(session.sortOption.field.displayName) (\(session.sortOption.order.displayName))",
                isActive: false
            )
        }
        .modifier(FilterMenuStyleModifier(isActive: false))
        .accessibilityLabel("Sort")
        .accessibilityValue("\(session.sortOption.field.displayName), \(session.sortOption.order.displayName)")
        .accessibilityHint("Changes item sort field and direction")
        .help("Sort items by Filename, Capture Date, or Star Rating")
    }
}

private struct FilterPillLabel: View {
    let systemImage: String?
    let iconColor: Color
    let title: String
    let isActive: Bool
    var activeTextColor: Color = Color.accentColor

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .foregroundStyle(iconColor)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.caption.weight(isActive ? .semibold : .regular))
                .foregroundStyle(isActive ? activeTextColor : Color.primary)
                .lineLimit(1)
            #if !os(macOS)
            Image(systemName: "chevron.down")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            #endif
        }
    }
}

private struct FilterMenuStyleModifier: ViewModifier {
    let isActive: Bool
    var activeTint: Color = .accentColor

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .menuStyle(.button)
            .buttonStyle(.bordered)
            .tint(isActive ? activeTint : nil)
            .controlSize(.small)
        #else
        content
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(isActive ? activeTint : nil)
            .controlSize(.small)
            .frame(minHeight: 44)
        #endif
    }
}

private struct CameraModelFilterMenu: View {
    let session: CullingSession

    var body: some View {
        let isActive = session.filterCriteria.isCameraModelActive
        let title = isActive
            ? "\(session.filterCriteria.cameraModels.count) Camera\(session.filterCriteria.cameraModels.count == 1 ? "" : "s")"
            : "Camera"

        Menu {
            CameraModelFilterMenuContent(session: session)
        } label: {
            FilterPillLabel(
                systemImage: "camera",
                iconColor: isActive ? Color.accentColor : .secondary,
                title: title,
                isActive: isActive
            )
        }
        .modifier(FilterMenuStyleModifier(isActive: isActive))
        .accessibilityLabel("Camera Model Filter")
        .accessibilityValue(
            isActive
                ? session.filterCriteria.cameraModels.sorted().joined(separator: ", ")
                : "All"
        )
        .accessibilityHint("Filters items by camera model")
    }
}

private struct CameraModelFilterMenuContent: View {
    let session: CullingSession

    var body: some View {
        let isActive = session.filterCriteria.isCameraModelActive
        let available = session.availableCameraModels

        if available.isEmpty {
            Text("No Camera Models Detected")
        } else {
            Section("Camera Models") {
                ForEach(available, id: \.self) { model in
                    let isSelected = session.filterCriteria.cameraModels.contains(model)
                    Toggle(
                        model,
                        isOn: Binding(
                            get: { isSelected },
                            set: { selected in
                                if selected {
                                    session.filterCriteria.cameraModels.insert(model)
                                } else {
                                    session.filterCriteria.cameraModels.remove(model)
                                }
                            }
                        )
                    )
                }
            }
        }

        if isActive {
            Section {
                Button {
                    session.filterCriteria.cameraModels.removeAll()
                } label: {
                    Label("Clear Camera Filters", systemImage: "xmark")
                }
            }
        }
    }
}

private struct LensModelFilterMenu: View {
    let session: CullingSession

    var body: some View {
        let isActive = session.filterCriteria.isLensModelActive
        let title = isActive
            ? "\(session.filterCriteria.lensModels.count) Lens\(session.filterCriteria.lensModels.count == 1 ? "" : "es")"
            : "Lens"

        Menu {
            LensModelFilterMenuContent(session: session)
        } label: {
            FilterPillLabel(
                systemImage: "circle.circle",
                iconColor: isActive ? Color.accentColor : .secondary,
                title: title,
                isActive: isActive
            )
        }
        .modifier(FilterMenuStyleModifier(isActive: isActive))
        .accessibilityLabel("Lens Model Filter")
        .accessibilityValue(
            isActive
                ? session.filterCriteria.lensModels.sorted().joined(separator: ", ")
                : "All"
        )
        .accessibilityHint("Filters items by lens model")
    }
}

private struct LensModelFilterMenuContent: View {
    let session: CullingSession

    var body: some View {
        let isActive = session.filterCriteria.isLensModelActive
        let available = session.availableLensModels

        if available.isEmpty {
            Text("No Lens Models Detected")
        } else {
            Section("Lens Models") {
                ForEach(available, id: \.self) { lens in
                    let isSelected = session.filterCriteria.lensModels.contains(lens)
                    Toggle(
                        lens,
                        isOn: Binding(
                            get: { isSelected },
                            set: { selected in
                                if selected {
                                    session.filterCriteria.lensModels.insert(lens)
                                } else {
                                    session.filterCriteria.lensModels.remove(lens)
                                }
                            }
                        )
                    )
                }
            }
        }

        if isActive {
            Section {
                Button {
                    session.filterCriteria.lensModels.removeAll()
                } label: {
                    Label("Clear Lens Filters", systemImage: "xmark")
                }
            }
        }
    }
}

struct FilterSearchFieldView: View {
    let session: CullingSession

    @FocusState private var isSearchFocused: Bool
    @State private var draftQuery: String = ""
    @State private var debounceTask: Task<Void, Never>?

    private func commitSearchQuery(_ query: String) {
        debounceTask?.cancel()
        debounceTask = nil
        if session.filterCriteria.searchQuery != query {
            session.filterCriteria.searchQuery = query
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .font(.subheadline)
                .accessibilityHidden(true)

            TextField(
                "Search filenames",
                text: $draftQuery
            )
                .textFieldStyle(.plain)
                #if os(iOS)
                .font(.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                #else
                .font(.caption)
                #endif
                .focused($isSearchFocused)
                .onAppear {
                    draftQuery = session.filterCriteria.searchQuery
                }
                .onDisappear {
                    // A reset can switch layout tiers before the old field observes the cleared query.
                    if debounceTask != nil,
                       session.currentFolderURL != nil,
                       draftQuery != session.filterCriteria.searchQuery {
                        commitSearchQuery(draftQuery)
                    } else {
                        debounceTask?.cancel()
                        debounceTask = nil
                    }
                }
                .onChange(of: draftQuery) { _, newValue in
                    guard newValue != session.filterCriteria.searchQuery else { return }
                    debounceTask?.cancel()
                    if newValue.isEmpty {
                        commitSearchQuery("")
                    } else {
                        debounceTask = Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            guard !Task.isCancelled else { return }
                            commitSearchQuery(newValue)
                        }
                    }
                }
                .onChange(of: session.filterCriteria.searchQuery) { _, newValue in
                    if draftQuery != newValue {
                        debounceTask?.cancel()
                        debounceTask = nil
                        draftQuery = newValue
                    }
                }
                .onChange(of: isSearchFocused) { _, newValue in
                    session.isSearchFieldFocused = newValue
                }
                .onChange(of: session.isSearchFieldFocused, initial: true) { _, newValue in
                    if isSearchFocused != newValue {
                        isSearchFocused = newValue
                    }
                }
                .onKeyPress(.escape) {
                    if !draftQuery.isEmpty || !session.filterCriteria.searchQuery.isEmpty {
                        draftQuery = ""
                        commitSearchQuery("")
                    } else {
                        isSearchFocused = false
                    }
                    return .handled
                }
                .onSubmit {
                    commitSearchQuery(draftQuery)
                    isSearchFocused = false
                }
        }
        .padding(.leading, 8)
        .padding(.trailing, draftQuery.isEmpty ? 8 : 32)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.12))
        )
        #if os(iOS)
        .frame(minHeight: 44)
        #endif
        .overlay(alignment: .trailing) {
            if !draftQuery.isEmpty {
                Button {
                    draftQuery = ""
                    commitSearchQuery("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.tertiary)
                        .font(.caption2)
                        #if os(iOS)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                        #else
                        .padding(.horizontal, 8)
                        #endif
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filename filter")
            }
        }
    }
}

struct MetadataIndexingIndicatorView: View {
    let session: CullingSession

    var body: some View {
        if session.isExifPreloading && session.totalExifTargetCount > 0 {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("Indexing EXIF… \(session.indexedExifCount)/\(session.totalExifTargetCount)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(Color.secondary.opacity(0.08))
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Indexing EXIF metadata, \(session.indexedExifCount) of \(session.totalExifTargetCount)")
            .help("Extracting EXIF metadata in background")
        }
    }
}

#if DEBUG
#Preview("Filter Bar", traits: .sizeThatFitsLayout) {
    let active: CullingSession = {
        let session = CullingSession(storageRootURL: .temporaryDirectory)
        session.filterCriteria = FilterCriteria(starRatingFilter: .minimum(3), cameraModels: ["X-T5"])
        return session
    }()
    let searched: CullingSession = {
        let session = CullingSession(storageRootURL: .temporaryDirectory)
        session.filterCriteria = FilterCriteria(searchQuery: "DSC_124", cameraModels: ["X-T5"])
        return session
    }()
    VStack(spacing: 12) {
        #if os(macOS)
        FilterCriteriaBarView(session: active).frame(width: 1160)
        FilterCriteriaBarView(session: searched).frame(width: 780)
        FilterCriteriaBarView(session: active).frame(width: 510)
        #else
        FilterCriteriaBarView(session: CullingSession(storageRootURL: .temporaryDirectory))
        FilterCriteriaBarView(session: active)
        FilterCriteriaBarView(session: searched)
        FilterCriteriaBarView(session: active).dynamicTypeSize(.xxLarge)
        #endif
    }
    #if os(iOS)
    .frame(width: 390)
    #endif
}
#endif
