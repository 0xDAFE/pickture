import SwiftUI

struct FilmstripRatingPreferences: DynamicProperty {
    @AppStorage("filmstrip.ratings.automatic") var automatic = true
    @AppStorage("filmstrip.ratings.flags") var flags = true
    @AppStorage("filmstrip.ratings.stars") var stars = false
    @AppStorage("filmstrip.ratings.colors") var colors = false
}

struct FilmstripRatingSection: View {
    private var ratings = FilmstripRatingPreferences()

    var body: some View {
        Section {
            Toggle("Fit Automatically", isOn: ratings.$automatic)
            if !ratings.automatic {
                Toggle("Flags", isOn: ratings.$flags)
                Toggle("Stars", isOn: ratings.$stars)
                Toggle("Color Labels", isOn: ratings.$colors)
            }
        } header: {
            Text("Filmstrip Rating Tools")
        } footer: {
            #if os(iOS)
            Text("Automatic keeps flags in reach and puts stars and colors in menus when space is limited. Turn it off to choose your tools.")
            #else
            Text("Automatic shows all three tools when they fit in one row and only flags otherwise. Turn it off to choose which tools to show.")
            #endif
        }
    }
}

struct FilmstripZoomPreferences: DynamicProperty {
    @AppStorage("filmstrip.maximumZoomPercent") var maximumPercent = FilmstripZoom.defaultMaximumPercent
    @AppStorage("filmstrip.showZoom") var showZoom = false
}

struct FilmstripNavigationPreferences: DynamicProperty {
    @AppStorage("filmstrip.disableNavigationAnimations") var disableNavigationAnimations = false
}

#if os(iOS)
struct FilmstripHapticPreferences: DynamicProperty {
    static let scrubbingEnabledKey = "filmstrip.haptics.scrubbing"
    @AppStorage(Self.scrubbingEnabledKey) var scrubbingEnabled = true
}
#endif

#if os(iOS)
private struct LibraryAppearanceSection: View {
    private var preferences = LibraryGridPreferences()

    var body: some View {
        Section {
            LibraryStylePicker(selection: preferences.$style)
                .accessibilityIdentifier("LibraryGridStyle")
        } header: {
            Text("Library")
        } footer: {
            Text("Pinch the grid to change thumbnail size. Touch and hold a thumbnail to rate, flag, or select it.")
        }
    }
}
#endif

struct SettingsSheetView: View {
    private var zoomPreferences = FilmstripZoomPreferences()
    private var navigationPreferences = FilmstripNavigationPreferences()
    #if os(iOS)
    private var hapticPreferences = FilmstripHapticPreferences()
    #endif
    @Bindable var session: CullingSession
    var showsDismissButton: Bool = true
    @Environment(\.dismiss) private var dismiss

    @ViewBuilder
    private var filmstripSettings: some View {
        Section {
            FilmstripDockPicker(session: session)

            Stepper(
                value: zoomPreferences.$maximumPercent,
                in: FilmstripZoom.maximumPercentRange,
                step: 50
            ) {
                LabeledContent("Maximum Zoom") {
                    Text("\(zoomPreferences.maximumPercent)%")
                        .monospacedDigit()
                }
            }
            Toggle("Show Zoom Percentage", isOn: zoomPreferences.$showZoom)
            Toggle("Edge Tap Navigation", isOn: $session.isBorderTapNavigationEnabled)
            Toggle(isOn: navigationPreferences.$disableNavigationAnimations) {
                Text("Disable Navigation Animations")
                Text("Switch between items instantly. Swipe Culling animations are unaffected.")
            }
            #if os(iOS)
            Toggle("Scrubbing Haptics", isOn: hapticPreferences.$scrubbingEnabled)
            #endif
        } header: {
            Text("Filmstrip & Touch")
        } footer: {
            #if os(iOS)
            Text("Tap a photo to hide the controls. Double-tap to zoom. At full view, swipe up for Info or down to return to the grid. With Edge Tap Navigation on, tap either side to change photos. Scrubbing Haptics plays subtle ticks when scrolling the thumbnail strip or using edge tap navigation.")
            #else
            Text("With Edge Tap Navigation enabled, tapping the left or right edge of a photo navigates to the previous or next item. Turn off to avoid accidental taps while holding your device.")
            #endif
        }

        FilmstripRatingSection()

        Section {
            Toggle("Swipe Culling", isOn: $session.isSwipeModeEnabled)

            NavigationLink {
                SwipeActionDetailEditorView(
                    title: "Swipe Right Action",
                    direction: .right,
                    action: $session.swipeRightAction
                )
            } label: {
                HStack {
                    Label("Swipe Right", systemImage: "arrow.right.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    Text(session.swipeRightAction.displayName)
                        .foregroundStyle(.secondary)
                }
            }

            NavigationLink {
                SwipeActionDetailEditorView(
                    title: "Swipe Left Action",
                    direction: .left,
                    action: $session.swipeLeftAction
                )
            } label: {
                HStack {
                    Label("Swipe Left", systemImage: "arrow.left.circle.fill")
                        .foregroundStyle(.red)
                    Spacer()
                    Text(session.swipeLeftAction.displayName)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Swipe Culling")
        } footer: {
            #if os(iOS)
            Text("Swipe left or right to apply your choices and advance. When zoomed in, drag to pan. Tap Undo or press ⌘Z to undo the last swipe.")
            #else
            Text("Swipe left or right on the central view in Filmstrip View to quickly apply single or combined ratings, flags, and color labels with auto-advance. Pinch to zoom (1x – 4x) remains active; panning when zoomed will not trigger a swipe. Undo anytime with ⌘Z.")
            #endif
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                #if os(iOS)
                LibraryAppearanceSection()
                filmstripSettings
                #endif
                Section {
                    HStack {
                        Text("Current Cache Usage")
                        Spacer()
                        Text("\(session.formattedCacheUsage) / \(session.formattedCacheLimit)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Cache Size Limit")
                            Spacer()
                            Text(session.formattedCacheLimit)
                                .font(.subheadline.weight(.semibold))
                        }

                        Slider(
                            value: $session.cacheSizeLimitMegabytes,
                            in: 250.0...(20.0 * 1_024.0),
                            step: 250.0
                        ) {
                            Text("Cache Size Limit")
                        } minimumValueLabel: {
                            Text("250 MB")
                                .font(.caption2)
                        } maximumValueLabel: {
                            Text("20 GB")
                                .font(.caption2)
                        }
                        #if os(macOS)
                        .labelsHidden()
                        #endif
                        .accessibilityValue(session.formattedCacheLimit)
                        .accessibilityHint("Adjusts cache limit from 250 megabytes to 20 gigabytes")

                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 74), spacing: 8)],
                            spacing: 8
                        ) {
                            ForEach(MediaCache.quotaPresetsBytes, id: \.bytes) { preset in
                                Button {
                                    session.setUserConfiguredCacheSizeLimitBytes(preset.bytes)
                                } label: {
                                    Text(preset.label)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.85)
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .tint(session.cacheSizeLimitBytes == preset.bytes ? .accentColor : .secondary)
                                #if os(iOS)
                                .controlSize(.small)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                                #else
                                .controlSize(.small)
                                #endif
                                .accessibilityAddTraits(session.cacheSizeLimitBytes == preset.bytes ? .isSelected : [])
                            }
                        }
                    }

                    Button(role: .destructive) {
                        Task {
                            await session.clearMediaCache()
                        }
                    } label: {
                        Label("Clear Cache", systemImage: "trash")
                    }
                } header: {
                    Text("Thumbnail & Preview Cache")
                } footer: {
                    Text("Oldest cached thumbnails are removed automatically when usage exceeds your limit (250 MB – 20 GB). Clearing the cache never deletes your ratings, flags, or unsynced changes.")
                }

                #if os(macOS)
                filmstripSettings
                #endif

                Section {
                    Picker("Shortcut Profile", selection: $session.shortcutProfileKind) {
                        ForEach(ShortcutProfileKind.allCases.filter { $0 != .custom || session.shortcutProfileKind == .custom }, id: \.self) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }

                    Toggle("Auto-Advance Selection (A)", isOn: $session.isAutoAdvanceEnabled)
                } header: {
                    Text("Shortcuts & Auto-Advance")
                } footer: {
                    Text("Lightroom profile maps ratings 0–5, flags P/X/U, labels 6–9. Capture One profile maps ratings 0–5, flags +/-/U, label *. Auto-Advance automatically moves selection to the next item immediately after applying a rating, flag, or label. Note: Capture One synchronizes XMP star ratings and color labels, but does not support pick/reject flags in XMP sidecars; when culling for Capture One, use Star Ratings or Color Labels.")
                }

                Section("Preview & Discovery Defaults") {
                    Picker("Default Preview Source", selection: $session.previewPreference) {
                        ForEach(PreviewSource.allCases, id: \.self) { source in
                            Text(source.displayName).tag(source)
                        }
                    }

                    Toggle("Include Subfolders", isOn: $session.isRecursiveSubfolderMode)
                }

                Section {
                    Button(role: .destructive) {
                        if session.pendingWritesCount > 0 {
                            session.isResetSyncStoreAlertPresented = true
                        } else {
                            Task {
                                await session.resetMetadataSyncStore()
                            }
                        }
                    } label: {
                        Label("Reset Local Sync Database", systemImage: "arrow.counterclockwise")
                    }
                } header: {
                    Text("Advanced / Troubleshooting")
                } footer: {
                    Text("Clears Pickture's local sync journal without deleting your media files or .xmp sidecars on disk. If unsaved changes have not yet synced to sidecars, a confirmation warning will be shown.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Pickture Settings")
            .sensoryFeedback(.selection, trigger: session.cacheSizeLimitBytes)
            .toolbar {
                if showsDismissButton {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            dismiss()
                        }
                    }
                }
            }
            .confirmationDialog(
                "Reset Local Sync Database?",
                isPresented: $session.isResetSyncStoreAlertPresented,
                titleVisibility: .visible
            ) {
                Button("Reset Sync Database", role: .destructive) {
                    session.isResetSyncStoreAlertPresented = false
                    Task {
                        await session.resetMetadataSyncStore()
                    }
                }
                Button("Cancel", role: .cancel) {
                    session.isResetSyncStoreAlertPresented = false
                }
            } message: {
                Text("You have \(session.pendingWritesCount) unsynced rating(s) or flag(s) that have not yet been written to .xmp sidecars. Resetting will discard these unsynced changes.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 540, minHeight: 480)
        #endif
    }
}

// MARK: - Swipe Action Detail Editor View

private enum PickFlagSelection: Hashable {
    case unchanged
    case flag(PickFlag)
}

private enum StarRatingSelection: Hashable {
    case unchanged
    case rating(Int)
}

private enum ColorLabelSelection: Hashable {
    case unchanged
    case color(ColorLabel)
}

struct SwipeActionDetailEditorView: View {
    let title: String
    let direction: SwipeDirection
    @Binding var action: CurationAction

    private var pickFlagBinding: Binding<PickFlagSelection> {
        Binding(
            get: {
                if let flag = action.pickFlagValue {
                    return .flag(flag)
                }
                return .unchanged
            },
            set: { newSelection in
                let flag: PickFlag? = switch newSelection {
                case .unchanged: nil
                case .flag(let f): f
                }
                action = CurationAction.make(
                    starRating: action.starRatingValue,
                    pickFlag: flag,
                    colorLabel: action.colorLabelValue
                )
            }
        )
    }

    private var starRatingBinding: Binding<StarRatingSelection> {
        Binding(
            get: {
                if let rating = action.starRatingValue {
                    return .rating(rating.value)
                }
                return .unchanged
            },
            set: { newSelection in
                let rating: StarRating? = switch newSelection {
                case .unchanged: nil
                case .rating(let r): StarRating(r)
                }
                action = CurationAction.make(
                    starRating: rating,
                    pickFlag: action.pickFlagValue,
                    colorLabel: action.colorLabelValue
                )
            }
        )
    }

    private var colorLabelBinding: Binding<ColorLabelSelection> {
        Binding(
            get: {
                if let label = action.colorLabelValue {
                    return .color(label)
                }
                return .unchanged
            },
            set: { newSelection in
                let label: ColorLabel? = switch newSelection {
                case .unchanged: nil
                case .color(let c): c
                }
                action = CurationAction.make(
                    starRating: action.starRatingValue,
                    pickFlag: action.pickFlagValue,
                    colorLabel: label
                )
            }
        )
    }

    var body: some View {
        Form {
            Section("Current Configuration") {
                HStack {
                    Text("Action Summary")
                    Spacer()
                    Text(action.displayName)
                        .font(.headline)
                        .foregroundStyle(direction == .right ? .green : .red)
                }

                HStack {
                    Text("Action Badge Preview")
                    Spacer()
                    SwipeActionBadgeView(action: action, direction: direction)
                        .scaleEffect(0.8)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Preview: \(direction == .right ? "Swipe Right" : "Swipe Left") applies \(action.displayName)")
                }
            }

            Section("Quick Presets") {
                if direction == .right {
                    Button("Default: Picked") {
                        action = .setPickFlag(.picked)
                    }
                    Button("Compound: Picked + 5 Stars") {
                        action = .compound(starRating: 5, pickFlag: .picked)
                    }
                    Button("Single: 5 Stars") {
                        action = .setStarRating(5)
                    }
                    Button("Compound: Picked + Green Label") {
                        action = .compound(pickFlag: .picked, colorLabel: .green)
                    }
                } else {
                    Button("Default: Rejected") {
                        action = .setPickFlag(.rejected)
                    }
                    Button("Compound: Rejected + Red Label") {
                        action = .compound(pickFlag: .rejected, colorLabel: .red)
                    }
                    Button("Single: Red Label") {
                        action = .setColorLabel(.red)
                    }
                    Button("Single: Unflagged") {
                        action = .setPickFlag(.unflagged)
                    }
                }
            }

            Section("Attributes (Combine for Compound Action)") {
                Picker("Pick Flag", selection: pickFlagBinding) {
                    Text("Unchanged").tag(PickFlagSelection.unchanged)
                    Text("Picked (P)").tag(PickFlagSelection.flag(.picked))
                    Text("Rejected (X)").tag(PickFlagSelection.flag(.rejected))
                    Text("Unflagged (U)").tag(PickFlagSelection.flag(.unflagged))
                }

                Picker("Star Rating", selection: starRatingBinding) {
                    Text("Unchanged").tag(StarRatingSelection.unchanged)
                    Text("0 Stars (Unrated)").tag(StarRatingSelection.rating(0))
                    ForEach(1...5, id: \.self) { star in
                        Text("\(star) Star\(star == 1 ? "" : "s")").tag(StarRatingSelection.rating(star))
                    }
                }

                LabeledContent("Color Label") {
                    HStack(spacing: 8) {
                        if let selectedColor = action.colorLabelValue, selectedColor != .none {
                            colorLabelIndicator(for: selectedColor)
                        }

                        Picker("Color Label", selection: colorLabelBinding) {
                            Text("Unchanged").tag(ColorLabelSelection.unchanged)
                            Text("Clear Color (None)").tag(ColorLabelSelection.color(.none))
                            ForEach(ColorLabel.allCases.filter { $0 != .none }, id: \.self) { label in
                                Text(label.displayName)
                                    .tag(ColorLabelSelection.color(label))
                            }
                        }
                        .labelsHidden()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(title)
        .sensoryFeedback(.selection, trigger: action)
    }

    @ViewBuilder
    private func colorLabelIndicator(for label: ColorLabel) -> some View {
        ColorLabelIndicatorView(
            label: label,
            diameter: 12,
            showEmptyAsTagIcon: false,
            strokeColor: .primary.opacity(0.25),
            showMonogramInline: true
        )
    }
}

struct FilmstripDockPicker: View {
    @Bindable var session: CullingSession

    var body: some View {
        #if os(iOS)
        Picker("Filmstrip Dock Position", selection: $session.filmstripDockOverride) {
            Text("Automatic").tag(FilmstripDockPosition?.none)
            ForEach(FilmstripDockPosition.allCases, id: \.self) { edge in
                Text(edge.displayName).tag(Optional(edge))
            }
        }
        #else
        Picker("Filmstrip Dock Position", selection: $session.filmstripDockPosition) {
            ForEach(FilmstripDockPosition.allCases, id: \.self) { edge in
                Text(edge.displayName).tag(edge)
            }
        }
        #endif
    }
}
