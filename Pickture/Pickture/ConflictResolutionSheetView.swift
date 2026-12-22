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
    @State private var changedOnDisk: Set<String> = []

    private var isCompact: Bool {
        horizontalSizeClass == .compact
    }

    static func resolveActiveItem(selectedItemID: String?, in items: [MediaItem]) -> MediaItem? {
        if let selectedItemID, let item = items.first(where: { $0.id == selectedItemID }) {
            return item
        }
        return items.first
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
        let items = session.conflictedItems
        let conflictCount = items.count
        let activeItem = Self.resolveActiveItem(selectedItemID: selectedItemID, in: items)
        let activeConflict = activeItem.flatMap { session.conflict(for: $0) }

        NavigationStack {
            VStack(spacing: 0) {
                if items.isEmpty {
                    ConflictAllResolvedView(onDone: { dismiss() })
                } else {
                    if let activeItem, changedOnDisk.contains(activeItem.id) {
                        Label("The file changed again. Review the updated values before applying your choices.",
                              systemImage: "arrow.triangle.2.circlepath")
                            .font(.subheadline.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(.orange.opacity(0.1))
                    }
                    ConflictMainContentView(
                        items: items,
                        activeItem: activeItem,
                        activeConflict: activeConflict,
                        isCompact: isCompact,
                        isResolving: isResolving,
                        cherryPickedMetadata: cherryPickedMetadata,
                        onSelectBulkTarget: { pendingBulkResolution = $0 },
                        onSelectItem: { item in
                            selectedItemID = item.id
                            initializeCherryPick(for: item)
                        },
                        onResolve: { item, strategy in
                            resolve(item, strategy: strategy)
                        },
                        comparisonSection: { conflict in
                            comparisonSection(conflict: conflict)
                        },
                        cherryPickingSection: { conflict in
                            cherryPickingSection(conflict: conflict)
                        }
                    )
                    .disabled(isResolving)
                }
            }
            .navigationTitle("Resolve Metadata Conflicts")
            .toolbarTitleDisplayMode(.inline)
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
            initializeSelection(from: items)
        }
        .onChange(of: session.activeConflictItemID) { _, newID in
            let currentItems = session.conflictedItems
            if let newID {
                selectedItemID = newID
            }
            let targetItem = Self.resolveActiveItem(selectedItemID: selectedItemID, in: currentItems)
            initializeCherryPick(for: targetItem)
        }
        .onChange(of: conflictCount) { _, newCount in
            if newCount == 0 {
                session.activeConflictItemID = nil
            } else {
                let currentItems = session.conflictedItems
                if let selectedItemID,
                   currentItems.contains(where: { $0.id == selectedItemID }) {
                    return
                }
                if let first = currentItems.first {
                    selectedItemID = first.id
                    initializeCherryPick(for: first)
                }
            }
        }
        .confirmationDialog(
            pendingBulkResolution == .local
                ? "Use Pickture Values for All \(conflictCount) Items?"
                : "Use Disk Values for All \(conflictCount) Items?",
            isPresented: isBulkConfirmationPresented,
            titleVisibility: .visible,
            presenting: pendingBulkResolution
        ) { target in
            switch target {
            case .local:
                Button("Use Pickture Values for All (\(conflictCount))", role: .destructive) {
                    pendingBulkResolution = nil
                    resolve(nil, strategy: .useLocal)
                }
            case .remote:
                Button("Use Disk Values for All (\(conflictCount))", role: .destructive) {
                    pendingBulkResolution = nil
                    resolve(nil, strategy: .useRemote)
                }
            }
            Button("Cancel", role: .cancel) {
                pendingBulkResolution = nil
            }
        } message: { target in
            switch target {
            case .local:
                Text("Use Pickture’s values for conflicting fields. Keep all other edits from both sides.")
            case .remote:
                Text("Use disk values for conflicting fields. Pickture will save any other local edits to the sidecars.")
            }
        }
        .sensoryFeedback(.success, trigger: conflictCount) { oldCount, newCount in
            newCount < oldCount
        }
        .sensoryFeedback(.error, trigger: resolutionErrorCounter)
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

    private enum ConflictField {
        case rating, flag, label

        static func disputed(in conflict: MetadataConflict) -> [Self] {
            var fields: [Self] = []
            if conflict.starRatingDiff.isConflicted { fields.append(.rating) }
            if conflict.pickFlagDiff.isConflicted { fields.append(.flag) }
            if conflict.colorLabelDiff.isConflicted { fields.append(.label) }
            return fields
        }
    }

    private func cherryPickingSection(conflict: MetadataConflict) -> some View {
        let fields = ConflictField.disputed(in: conflict)
        return VStack(alignment: .leading, spacing: 12) {
            Text("Choose Values for Conflicting Fields")
                .font(.headline)
            Text("Pickture keeps edits to other fields from both sides automatically.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            VStack(spacing: isCompact ? 16 : 12) {
                ForEach(fields, id: \.self) { field in
                    VStack(spacing: 16) {
                        if isCompact && field != fields.first { Divider() }
                        switch (field, isCompact) {
                        case (.rating, true): compactStarRatingSelector(conflict: conflict)
                        case (.rating, false): regularStarRatingSelector(conflict: conflict)
                        case (.flag, true): compactPickFlagSelector(conflict: conflict)
                        case (.flag, false): regularPickFlagSelector(conflict: conflict)
                        case (.label, true): compactColorLabelSelector(conflict: conflict)
                        case (.label, false): regularColorLabelSelector(conflict: conflict)
                        }
                    }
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
                        colorLabelIndicator(for: cherryPickedMetadata.colorLabel)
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
                    colorLabelIndicator(for: cherryPickedMetadata.colorLabel)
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
    private func colorLabelIndicator(for label: ColorLabel) -> some View {
        ColorLabelIndicatorView(
            label: label,
            diameter: 10,
            showEmptyAsTagIcon: false,
            strokeColor: .primary.opacity(0.25),
            showMonogramInline: true
        )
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

    private func initializeSelection(from items: [MediaItem]) {
        if let activeID = session.activeConflictItemID,
           items.contains(where: { $0.id == activeID }) {
            selectedItemID = activeID
        } else {
            selectedItemID = items.first?.id
        }
        let targetItem = Self.resolveActiveItem(selectedItemID: selectedItemID, in: items)
        initializeCherryPick(for: targetItem)
    }

    private func initializeCherryPick(for item: MediaItem?) {
        if let item, let conflict = session.conflict(for: item) {
            // Only conflicting fields have editors. Seed a fresh selection for each review.
            cherryPickedMetadata = conflict.local
        }
    }

    private func resolve(_ item: MediaItem?, strategy: ConflictResolutionStrategy) {
        guard !isResolving else { return }
        isResolving = true
        Task {
            defer { isResolving = false }
            do {
                if let item {
                    try await session.resolveConflict(for: item, strategy: strategy)
                } else {
                    try await session.resolveAllConflicts(strategy: strategy)
                }

                let remaining = session.conflictedItems
                guard !remaining.isEmpty else {
                    session.isConflictSheetPresented = false
                    return
                }

                let next: MediaItem?
                if let item {
                    if session.syncState(for: item) == .conflicted {
                        changedOnDisk.insert(item.id)
                        next = item
                    } else {
                        changedOnDisk.remove(item.id)
                        next = remaining.first
                    }
                } else {
                    changedOnDisk = Set(remaining.map(\.id))
                    next = remaining.first
                }
                selectedItemID = next?.id
                initializeCherryPick(for: next)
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

private struct ConflictAllResolvedView: View {
    let onDone: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("All Conflicts Resolved", systemImage: "checkmark.seal.fill")
                .foregroundStyle(.green)
        } description: {
            Text("All sidecars on disk have been synchronized with your curation decisions.")
        } actions: {
            #if os(iOS)
            Button("Done", action: onDone)
                .buttonStyle(.borderedProminent)
            #endif
        }
        .padding()
    }
}

private struct ConflictMainContentView<ComparisonContent: View, CherryPickingContent: View>: View {
    let items: [MediaItem]
    let activeItem: MediaItem?
    let activeConflict: MetadataConflict?
    let isCompact: Bool
    let isResolving: Bool
    let cherryPickedMetadata: CurationMetadata
    let onSelectBulkTarget: (BulkResolutionTarget) -> Void
    let onSelectItem: (MediaItem) -> Void
    let onResolve: (MediaItem, ConflictResolutionStrategy) -> Void
    @ViewBuilder let comparisonSection: (MetadataConflict) -> ComparisonContent
    @ViewBuilder let cherryPickingSection: (MetadataConflict) -> CherryPickingContent

    var body: some View {
        VStack(spacing: 0) {
            if items.count > 1 {
                ConflictBatchActionsBarView(
                    count: items.count,
                    isCompact: isCompact,
                    isResolving: isResolving,
                    onSelectBulkTarget: onSelectBulkTarget
                )
                Divider()
                ConflictSelectorTabBarView(
                    items: items,
                    activeItemID: activeItem?.id,
                    onSelectItem: onSelectItem
                )
                Divider()
            }

            if let item = activeItem, let conflict = activeConflict {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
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

                        comparisonSection(conflict)
                        cherryPickingSection(conflict)

                        ConflictResolutionActionButtonsView(
                            item: item,
                            isCompact: isCompact,
                            cherryPickedMetadata: cherryPickedMetadata,
                            onResolve: onResolve
                        )
                        .disabled(isResolving)
                    }
                    .padding(isCompact ? 16 : 20)
                }
            } else {
                ContentUnavailableView("No Conflict Selected", systemImage: "questionmark")
            }
        }
    }
}

private struct ConflictSelectorTabBarView: View {
    let items: [MediaItem]
    let activeItemID: String?
    let onSelectItem: (MediaItem) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 8) {
                ForEach(items) { item in
                    let isSelected = item.id == activeItemID
                    Button {
                        onSelectItem(item)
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
    }
}

private struct ConflictBatchActionsBarView: View {
    let count: Int
    let isCompact: Bool
    let isResolving: Bool
    let onSelectBulkTarget: (BulkResolutionTarget) -> Void

    private var summaryLabel: some View {
        Label(
            "\(count) Conflicted Item\(count == 1 ? "" : "s")",
            systemImage: "exclamationmark.triangle.fill"
        )
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.orange)
    }

    var body: some View {
        Group {
            if isCompact {
                VStack(alignment: .leading, spacing: 10) {
                    summaryLabel
                    VStack(spacing: 8) {
                        ConflictBulkActionButtonsView(
                            count: count,
                            fullWidth: true,
                            isResolving: isResolving,
                            onSelectBulkTarget: onSelectBulkTarget
                        )
                    }
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        summaryLabel
                        Spacer()
                        ConflictBulkActionButtonsView(
                            count: count,
                            fullWidth: false,
                            isResolving: isResolving,
                            onSelectBulkTarget: onSelectBulkTarget
                        )
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        summaryLabel
                        HStack(spacing: 10) {
                            ConflictBulkActionButtonsView(
                                count: count,
                                fullWidth: false,
                                isResolving: isResolving,
                                onSelectBulkTarget: onSelectBulkTarget
                            )
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.orange.opacity(0.1))
    }
}

private struct ConflictBulkActionButtonsView: View {
    let count: Int
    let fullWidth: Bool
    let isResolving: Bool
    let onSelectBulkTarget: (BulkResolutionTarget) -> Void

    var body: some View {
        Button {
            onSelectBulkTarget(.local)
        } label: {
            Text("Use Pickture Values for All (\(count))")
                .frame(maxWidth: fullWidth ? .infinity : nil)
        }
        .buttonStyle(.bordered)
        .disabled(isResolving)

        Button {
            onSelectBulkTarget(.remote)
        } label: {
            Text("Use Disk Values for All (\(count))")
                .frame(maxWidth: fullWidth ? .infinity : nil)
        }
        .buttonStyle(.bordered)
        .disabled(isResolving)
    }
}

private struct ConflictResolutionActionButtonsView: View {
    let item: MediaItem
    let isCompact: Bool
    let cherryPickedMetadata: CurationMetadata
    let onResolve: (MediaItem, ConflictResolutionStrategy) -> Void

    var body: some View {
        let layout = isCompact
            ? AnyLayout(VStackLayout(spacing: 10))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            Button {
                onResolve(item, .useLocal)
            } label: {
                Label("Use Pickture Values", systemImage: "arrow.left.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)

            Button {
                onResolve(item, .useRemote)
            } label: {
                Label("Use Disk Values", systemImage: "arrow.right.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)

            Button {
                onResolve(item, .cherryPick(cherryPickedMetadata))
            } label: {
                Label("Apply Selected Fields", systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }
}
