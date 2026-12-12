import SwiftUI

private enum BulkResolutionTarget {
    case local
    case remote
}

struct ConflictResolutionSheetView: View {
    @Bindable var session: CullingSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    @State private var selectedItemID: String?
    @State private var cherryPickedMetadata: CurationMetadata = CurationMetadata()
    @State private var isResolving = false
    @State private var pendingBulkResolution: BulkResolutionTarget?
    @State private var resolutionErrorCounter = 0

    private var isCompact: Bool {
        horizontalSizeClass == .compact
    }

    private var conflictedItems: [MediaItem] {
        session.conflictedItems
    }

    private var currentItem: MediaItem? {
        if let selectedItemID, let item = conflictedItems.first(where: { $0.id == selectedItemID }) {
            return item
        }
        return conflictedItems.first
    }

    private var currentConflict: MetadataConflict? {
        guard let item = currentItem else { return nil }
        return session.conflict(for: item)
    }

    private var isBulkConfirmationPresented: Binding<Bool> {
        Binding(
            get: { pendingBulkResolution != nil },
            set: { isPresented in
                if !isPresented {
                    pendingBulkResolution = nil
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if conflictedItems.isEmpty {
                    allResolvedView
                } else {
                    mainConflictContentView
                }
            }
            .navigationTitle("Resolve Metadata Conflicts")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 520)
        #endif
        .onAppear {
            initializeSelection()
        }
        .onChange(of: session.activeConflictItemID) { _, newID in
            if let newID {
                selectedItemID = newID
            }
            initializeCherryPick()
        }
        .onChange(of: conflictedItems.count) { _, newCount in
            if newCount == 0 {
                session.activeConflictItemID = nil
            } else if currentItem == nil {
                selectedItemID = conflictedItems.first?.id
                initializeCherryPick()
            }
        }
        .confirmationDialog(
            pendingBulkResolution == .local
                ? "Keep Pickture for All \(conflictedItems.count) Items?"
                : "Keep File on Disk for All \(conflictedItems.count) Items?",
            isPresented: isBulkConfirmationPresented,
            titleVisibility: .visible,
            presenting: pendingBulkResolution
        ) { target in
            switch target {
            case .local:
                Button("Keep Pickture for All (\(conflictedItems.count))", role: .destructive) {
                    pendingBulkResolution = nil
                    resolveAllWithLocal()
                }
            case .remote:
                Button("Keep File on Disk for All (\(conflictedItems.count))", role: .destructive) {
                    pendingBulkResolution = nil
                    resolveAllWithRemote()
                }
            }
            Button("Cancel", role: .cancel) {
                pendingBulkResolution = nil
            }
        } message: { target in
            switch target {
            case .local:
                Text("This will overwrite metadata in .xmp sidecars on disk for all \(conflictedItems.count) conflicted items with Pickture's values.")
            case .remote:
                Text("This will replace Pickture's ratings, flags, and color labels for all \(conflictedItems.count) conflicted items with the values from the .xmp files on disk.")
            }
        }
        .sensoryFeedback(.success, trigger: conflictedItems.count) { oldCount, newCount in
            newCount < oldCount
        }
        .sensoryFeedback(.error, trigger: resolutionErrorCounter)
    }

    private var allResolvedView: some View {
        ContentUnavailableView {
            Label("All Conflicts Resolved", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
        } description: {
            Text("All sidecars on disk have been synchronized with your curation decisions.")
        } actions: {
            Button("Done") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
    }

    private var mainConflictContentView: some View {
        VStack(spacing: 0) {
            // Batch Actions Bar (when multiple items are conflicted)
            if conflictedItems.count > 1 {
                batchActionsBar
                Divider()
            }

            // Conflicted items selector tab bar if > 1
            if conflictedItems.count > 1 {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(conflictedItems) { item in
                            let isSelected = item.id == currentItem?.id
                            Button {
                                selectedItemID = item.id
                                initializeCherryPick()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "exclamationmark.circle.fill")
                                        .foregroundStyle(.orange)
                                        .accessibilityHidden(true)
                                    Text(item.displayFileName)
                                        .font(.caption.weight(.medium))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                #if os(iOS)
                                .frame(minHeight: 36)
                                #endif
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(isSelected ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.1))
                                )
                            }
                            .buttonStyle(.plain)
                            #if os(iOS)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                            #endif
                            .accessibilityLabel(item.displayFileName)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .scrollIndicators(.hidden)
                Divider()
            }

            if let item = currentItem, let conflict = currentConflict {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        // Header info
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.displayFileName)
                                    .font(.title3.weight(.bold))
                                if !item.relativeDirectoryPath.isEmpty {
                                    Text(item.relativeDirectoryPath)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text(item.badgeText)
                                .font(.caption.weight(.bold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.black.opacity(0.75), in: Capsule())
                                .foregroundStyle(.yellow)
                                .fixedSize(horizontal: true, vertical: false)
                                .accessibilityLabel("Format: \(item.badgeText)")
                        }

                        // Comparison Card
                        comparisonSection(conflict: conflict)

                        // Per-Field Selector
                        cherryPickingSection(conflict: conflict)

                        // Action Buttons for this item
                        resolutionActionButtons
                            .disabled(isResolving)
                    }
                    .padding(isCompact ? 16 : 20)
                }
            } else {
                ContentUnavailableView("No Conflict Selected", systemImage: "questionmark")
            }
        }
    }

    @ViewBuilder
    private var batchActionsBar: some View {
        let count = conflictedItems.count
        let summaryLabel = Label(
            "\(count) Conflicted Item\(count == 1 ? "" : "s")",
            systemImage: "exclamationmark.triangle.fill"
        )
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.orange)

        Group {
            if isCompact {
                VStack(alignment: .leading, spacing: 10) {
                    summaryLabel

                    VStack(spacing: 8) {
                        Button {
                            pendingBulkResolution = .local
                        } label: {
                            Text("Keep Pickture for All (\(count))")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isResolving)

                        Button {
                            pendingBulkResolution = .remote
                        } label: {
                            Text("Keep File on Disk for All (\(count))")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isResolving)
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        summaryLabel
                        Spacer()
                        Button("Keep Pickture for All (\(count))") {
                            pendingBulkResolution = .local
                        }
                        .buttonStyle(.bordered)
                        .disabled(isResolving)

                        Button("Keep File on Disk for All (\(count))") {
                            pendingBulkResolution = .remote
                        }
                        .buttonStyle(.bordered)
                        .disabled(isResolving)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        summaryLabel
                        HStack(spacing: 10) {
                            Button("Keep Pickture for All (\(count))") {
                                pendingBulkResolution = .local
                            }
                            .buttonStyle(.bordered)
                            .disabled(isResolving)

                            Button("Keep File on Disk for All (\(count))") {
                                pendingBulkResolution = .remote
                            }
                            .buttonStyle(.bordered)
                            .disabled(isResolving)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.orange.opacity(0.1))
    }

    @ViewBuilder
    private var resolutionActionButtons: some View {
        if isCompact {
            VStack(spacing: 10) {
                Button {
                    resolveCurrentItem(strategy: .useLocal)
                } label: {
                    Label("Keep Pickture", systemImage: "arrow.left.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    resolveCurrentItem(strategy: .useRemote)
                } label: {
                    Label("Keep File on Disk", systemImage: "arrow.right.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    resolveCurrentItem(strategy: .cherryPick(cherryPickedMetadata))
                } label: {
                    Label("Apply Selected Fields", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        } else {
            HStack(spacing: 12) {
                Button {
                    resolveCurrentItem(strategy: .useLocal)
                } label: {
                    Label("Keep Pickture", systemImage: "arrow.left.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    resolveCurrentItem(strategy: .useRemote)
                } label: {
                    Label("Keep File on Disk", systemImage: "arrow.right.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)

                Button {
                    resolveCurrentItem(strategy: .cherryPick(cherryPickedMetadata))
                } label: {
                    Label("Apply Selected Fields", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
    }

    private func comparisonSection(conflict: MetadataConflict) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Metadata Comparison")
                .font(.headline)

            if isCompact {
                VStack(spacing: 10) {
                    compactComparisonCard(
                        fieldTitle: "Star Rating",
                        isConflicted: conflict.starRatingDiff.isConflicted,
                        baseView: { fieldValueView(rating: conflict.base?.starRating) },
                        localView: { fieldValueView(rating: conflict.local.starRating, isLocal: true) },
                        remoteView: { fieldValueView(rating: conflict.remote.starRating, isRemote: true) }
                    )

                    compactComparisonCard(
                        fieldTitle: "Pick Flag",
                        isConflicted: conflict.pickFlagDiff.isConflicted,
                        baseView: { fieldValueView(flag: conflict.base?.pickFlag) },
                        localView: { fieldValueView(flag: conflict.local.pickFlag, isLocal: true) },
                        remoteView: { fieldValueView(flag: conflict.remote.pickFlag, isRemote: true) }
                    )

                    compactComparisonCard(
                        fieldTitle: "Color Label",
                        isConflicted: conflict.colorLabelDiff.isConflicted,
                        baseView: { fieldValueView(label: conflict.base?.colorLabel) },
                        localView: { fieldValueView(label: conflict.local.colorLabel, isLocal: true) },
                        remoteView: { fieldValueView(label: conflict.remote.colorLabel, isRemote: true) }
                    )
                }
            } else {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 12) {
                    GridRow {
                        Text("Field")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        Text("Last Synced")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        Text("Pickture")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(Color.accentColor)
                        Text("File on Disk (.xmp)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.orange)
                    }
                    Divider()

                    // Star Rating
                    GridRow {
                        fieldHeaderLabel("Star Rating", isConflicted: conflict.starRatingDiff.isConflicted)
                        fieldValueView(rating: conflict.base?.starRating)
                        fieldValueView(rating: conflict.local.starRating, isLocal: true)
                        fieldValueView(rating: conflict.remote.starRating, isRemote: true)
                    }

                    Divider()

                    // Pick Flag
                    GridRow {
                        fieldHeaderLabel("Pick Flag", isConflicted: conflict.pickFlagDiff.isConflicted)
                        fieldValueView(flag: conflict.base?.pickFlag)
                        fieldValueView(flag: conflict.local.pickFlag, isLocal: true)
                        fieldValueView(flag: conflict.remote.pickFlag, isRemote: true)
                    }

                    Divider()

                    // Color Label
                    GridRow {
                        fieldHeaderLabel("Color Label", isConflicted: conflict.colorLabelDiff.isConflicted)
                        fieldValueView(label: conflict.base?.colorLabel)
                        fieldValueView(label: conflict.local.colorLabel, isLocal: true)
                        fieldValueView(label: conflict.remote.colorLabel, isRemote: true)
                    }
                }
                .padding(16)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(.quaternary.opacity(0.35))
                )
            }
        }
    }

    private func compactComparisonCard<BaseContent: View, LocalContent: View, RemoteContent: View>(
        fieldTitle: String,
        isConflicted: Bool,
        @ViewBuilder baseView: () -> BaseContent,
        @ViewBuilder localView: () -> LocalContent,
        @ViewBuilder remoteView: () -> RemoteContent
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            fieldHeaderLabel(fieldTitle, isConflicted: isConflicted)

            Divider()

            HStack {
                Text("Last Synced")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                baseView()
            }

            HStack {
                Text("Pickture")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                localView()
            }

            HStack {
                Text("File on Disk (.xmp)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Spacer()
                remoteView()
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(.quaternary.opacity(0.35))
        )
    }

    private func fieldHeaderLabel(_ title: String, isConflicted: Bool) -> some View {
        HStack(spacing: 4) {
            if isConflicted {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.caption2)
                    .accessibilityLabel("Conflict")
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
        }
    }

    private func cherryPickingSection(conflict: MetadataConflict) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose Per Field")
                .font(.headline)

            VStack(spacing: isCompact ? 16 : 12) {
                if isCompact {
                    compactStarRatingSelector(conflict: conflict)
                    Divider()
                    compactPickFlagSelector(conflict: conflict)
                    Divider()
                    compactColorLabelSelector(conflict: conflict)
                } else {
                    regularStarRatingSelector(conflict: conflict)
                    regularPickFlagSelector(conflict: conflict)
                    regularColorLabelSelector(conflict: conflict)
                }
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(.quaternary.opacity(0.35))
            )
        }
    }

    private func compactStarRatingSelector(conflict: MetadataConflict) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Star Rating")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Menu {
                    Button("Unrated") {
                        cherryPickedMetadata.starRating = StarRating(0)
                    }
                    ForEach(1...5, id: \.self) { stars in
                        Button("\(stars) Star\(stars == 1 ? "" : "s")") {
                            cherryPickedMetadata.starRating = StarRating(stars)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(cherryPickedMetadata.starRating.value == 0 ? "Unrated" : "\(cherryPickedMetadata.starRating.value) ★")
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Star Rating")
                .accessibilityValue(cherryPickedMetadata.starRating.value == 0 ? "Unrated" : "\(cherryPickedMetadata.starRating.value) of 5 stars")
            }

            HStack(spacing: 8) {
                Button("Pickture (\(conflict.local.starRating.value)★)") {
                    cherryPickedMetadata.starRating = conflict.local.starRating
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)

                Button("Disk (\(conflict.remote.starRating.value)★)") {
                    cherryPickedMetadata.starRating = conflict.remote.starRating
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)
            }
            #if os(iOS)
            .controlSize(.regular)
            #else
            .controlSize(.small)
            #endif
        }
    }

    private func compactPickFlagSelector(conflict: MetadataConflict) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Pick Flag")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("Pick Flag", selection: $cherryPickedMetadata.pickFlag) {
                    ForEach(PickFlag.allCases, id: \.self) { flag in
                        Text(flag.displayName).tag(flag)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
            }

            HStack(spacing: 8) {
                Button("Pickture (\(conflict.local.pickFlag.displayName))") {
                    cherryPickedMetadata.pickFlag = conflict.local.pickFlag
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)

                Button("Disk (\(conflict.remote.pickFlag.displayName))") {
                    cherryPickedMetadata.pickFlag = conflict.remote.pickFlag
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)
            }
            #if os(iOS)
            .controlSize(.regular)
            #else
            .controlSize(.small)
            #endif
        }
    }

    private func compactColorLabelSelector(conflict: MetadataConflict) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Color Label")
                    .font(.subheadline.weight(.medium))
                Spacer()
                HStack(spacing: 6) {
                    if cherryPickedMetadata.colorLabel != .none {
                        colorSwatchCircle(for: cherryPickedMetadata.colorLabel)
                    }
                    Picker("Color Label", selection: $cherryPickedMetadata.colorLabel) {
                        ForEach(ColorLabel.allCases, id: \.self) { label in
                            Text(label.displayName).tag(label)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
            }

            HStack(spacing: 8) {
                Button("Pickture (\(conflict.local.colorLabel.displayName))") {
                    cherryPickedMetadata.colorLabel = conflict.local.colorLabel
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)

                Button("Disk (\(conflict.remote.colorLabel.displayName))") {
                    cherryPickedMetadata.colorLabel = conflict.remote.colorLabel
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)
            }
            #if os(iOS)
            .controlSize(.regular)
            #else
            .controlSize(.small)
            #endif
        }
    }

    private func regularStarRatingSelector(conflict: MetadataConflict) -> some View {
        HStack {
            Text("Star Rating")
                .font(.subheadline.weight(.medium))
                .frame(width: 110, alignment: .leading)

            Picker("Star Rating", selection: $cherryPickedMetadata.starRating) {
                Text("0 ★")
                    .tag(StarRating(0))
                    .accessibilityLabel("Unrated, 0 stars")
                ForEach(1...5, id: \.self) { stars in
                    Text("\(stars) ★")
                        .tag(StarRating(stars))
                        .accessibilityLabel("\(stars) Star\(stars == 1 ? "" : "s")")
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Button("Pickture (\(conflict.local.starRating.value)★)") {
                cherryPickedMetadata.starRating = conflict.local.starRating
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Disk (\(conflict.remote.starRating.value)★)") {
                cherryPickedMetadata.starRating = conflict.remote.starRating
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private func regularPickFlagSelector(conflict: MetadataConflict) -> some View {
        HStack {
            Text("Pick Flag")
                .font(.subheadline.weight(.medium))
                .frame(width: 110, alignment: .leading)

            Picker("Pick Flag", selection: $cherryPickedMetadata.pickFlag) {
                Text(PickFlag.unflagged.displayName).tag(PickFlag.unflagged)
                Text(PickFlag.picked.displayName).tag(PickFlag.picked)
                Text(PickFlag.rejected.displayName).tag(PickFlag.rejected)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Button("Pickture (\(conflict.local.pickFlag.displayName))") {
                cherryPickedMetadata.pickFlag = conflict.local.pickFlag
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Disk (\(conflict.remote.pickFlag.displayName))") {
                cherryPickedMetadata.pickFlag = conflict.remote.pickFlag
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private func regularColorLabelSelector(conflict: MetadataConflict) -> some View {
        HStack {
            Text("Color Label")
                .font(.subheadline.weight(.medium))
                .frame(width: 110, alignment: .leading)

            HStack(spacing: 6) {
                if cherryPickedMetadata.colorLabel != .none {
                    colorSwatchCircle(for: cherryPickedMetadata.colorLabel)
                }
                Picker("Color Label", selection: $cherryPickedMetadata.colorLabel) {
                    ForEach(ColorLabel.allCases, id: \.self) { label in
                        Text(label.displayName).tag(label)
                    }
                }
                .labelsHidden()
            }

            Spacer(minLength: 8)

            Button("Pickture (\(conflict.local.colorLabel.displayName))") {
                cherryPickedMetadata.colorLabel = conflict.local.colorLabel
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("Disk (\(conflict.remote.colorLabel.displayName))") {
                cherryPickedMetadata.colorLabel = conflict.remote.colorLabel
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private func colorSwatchCircle(for label: ColorLabel) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(label == .none ? Color.secondary.opacity(0.3) : label.displayColor)
                .frame(width: 10, height: 10)
                .overlay(
                    Circle()
                        .strokeBorder(.primary.opacity(0.25), lineWidth: 0.5)
                )
            if differentiateWithoutColor && label != .none {
                Text(label.shortBadgeText)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func fieldValueView(rating: StarRating?, isLocal: Bool = false, isRemote: Bool = false) -> some View {
        if let rating {
            HStack(spacing: 2) {
                if rating.value == 0 {
                    Text("Unrated (0)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(1...5, id: \.self) { index in
                        Image(systemName: index <= rating.value ? "star.fill" : "star")
                            .font(.caption2)
                            .foregroundStyle(index <= rating.value ? .yellow : .secondary.opacity(0.4))
                    }
                    Text("(\(rating.value))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(rating.value == 0 ? "Unrated" : "\(rating.value) of 5 stars")
        } else {
            Text("—")
                .foregroundStyle(.tertiary)
                .accessibilityLabel("None")
        }
    }

    @ViewBuilder
    private func fieldValueView(flag: PickFlag?, isLocal: Bool = false, isRemote: Bool = false) -> some View {
        if let flag {
            HStack(spacing: 4) {
                switch flag {
                case .picked:
                    Image(systemName: "flag.fill")
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    Text(flag.displayName)
                case .unflagged:
                    Image(systemName: "flag")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(flag.displayName)
                case .rejected:
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.red)
                        .accessibilityHidden(true)
                    Text(flag.displayName)
                }
            }
            .font(.caption.weight(.medium))
        } else {
            Text("—")
                .foregroundStyle(.tertiary)
                .accessibilityLabel("None")
        }
    }

    @ViewBuilder
    private func fieldValueView(label: ColorLabel?, isLocal: Bool = false, isRemote: Bool = false) -> some View {
        if let label {
            HStack(spacing: 6) {
                Circle()
                    .fill(label == .none ? Color.secondary.opacity(0.3) : label.displayColor)
                    .frame(width: 10, height: 10)
                    .overlay(
                        Circle()
                            .strokeBorder(.primary.opacity(0.25), lineWidth: 0.5)
                    )
                    .accessibilityHidden(true)
                Text(differentiateWithoutColor && label != .none ? "\(label.displayName) (\(label.shortBadgeText))" : label.displayName)
                    .font(.caption.weight(.medium))
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(label == .none ? "No color label" : "\(label.displayName) label")
        } else {
            Text("—")
                .foregroundStyle(.tertiary)
                .accessibilityLabel("None")
        }
    }

    private func initializeSelection() {
        if let activeID = session.activeConflictItemID,
           conflictedItems.contains(where: { $0.id == activeID }) {
            selectedItemID = activeID
        } else {
            selectedItemID = conflictedItems.first?.id
        }
        initializeCherryPick()
    }

    private func initializeCherryPick() {
        if let conflict = currentConflict {
            // Default cherry-pick starts from Pickture's current local curation values.
            self.cherryPickedMetadata = conflict.local
        }
    }

    private func resolveCurrentItem(strategy: ConflictResolutionStrategy) {
        guard let item = currentItem else { return }
        isResolving = true
        Task {
            defer { isResolving = false }
            do {
                try await session.resolveConflict(for: item, strategy: strategy)
                if let next = conflictedItems.first {
                    selectedItemID = next.id
                    initializeCherryPick()
                } else {
                    session.isConflictSheetPresented = false
                }
            } catch {
                handleResolutionError(error)
            }
        }
    }

    private func resolveAllWithLocal() {
        isResolving = true
        Task {
            defer { isResolving = false }
            do {
                try await session.resolveAllConflictsWithLocal()
                session.isConflictSheetPresented = false
            } catch {
                handleResolutionError(error)
            }
        }
    }

    private func resolveAllWithRemote() {
        isResolving = true
        Task {
            defer { isResolving = false }
            do {
                try await session.resolveAllConflictsWithRemote()
                session.isConflictSheetPresented = false
            } catch {
                handleResolutionError(error)
            }
        }
    }

    private func handleResolutionError(_ error: Error) {
        resolutionErrorCounter += 1
        session.recordSyncError(error)
    }
}
