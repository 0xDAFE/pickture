#if os(iOS)
import SwiftUI

/// Only changes the flag dimension. Ratings, camera, filename, and other
/// criteria can be narrowed with these shortcuts without losing the query.
struct LibraryFlagPicker: View {
    @Bindable var session: CullingSession
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let flags = session.filterCriteria.pickFlags
        if dynamicTypeSize.isAccessibilitySize || flags.count > 1 || flags.contains(.unflagged) {
            Menu {
                Button("All Flags") { session.filterCriteria.pickFlags = [] }
                ForEach(PickFlag.allCases, id: \.self) { flag in
                    Toggle(flag.displayName, isOn: Binding(
                        get: { session.filterCriteria.pickFlags.contains(flag) },
                        set: { included in
                            if included {
                                session.filterCriteria.pickFlags.insert(flag)
                            } else {
                                session.filterCriteria.pickFlags.remove(flag)
                            }
                        }
                    ))
                }
            } label: {
                let title = flags.count > 1 ? "Flags (\(flags.count))" : (flags.first?.displayName ?? "All")
                Label(title, systemImage: "flag")
            }
            .labelStyle(.titleAndIcon)
        } else {
            Picker("Pick Flag", selection: $session.filterCriteria.pickFlags) {
                Text("All").tag(Set<PickFlag>())
                Text("Picked").tag(Set([PickFlag.picked]))
                Text("Rejected").tag(Set([PickFlag.rejected]))
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("FlagFilter")
        }
    }
}

struct LibraryFilterStatus: View {
    let session: CullingSession

    var body: some View {
        if session.isSearchFieldFocused {
            HStack(spacing: 10) {
                FilterSearchFieldView(session: session)
                Button("Done") { session.isSearchFieldFocused = false }
                    .frame(minHeight: 44)
            }
            .padding(.horizontal)
            .padding(.vertical, 4)
        } else if session.filterCriteria.isActive {
            HStack {
                Label(summary, systemImage: "line.3.horizontal.decrease.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.tint)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if !session.visibleItems.isEmpty {
                    Button("Reset", action: session.resetFilters)
                        .font(.subheadline.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("Reset Filters")
                }
            }
            .frame(minHeight: 44)
            .padding(.horizontal)
        }
    }

    private var summary: String {
        let filter = session.filterCriteria
        var parts: [String] = []
        if filter.isSearchActive { parts.append("“\(filter.searchQuery)”") }
        if let rating = filter.starRatingFilter, filter.isStarRatingActive {
            switch rating.mode {
            case .minimum: parts.append("≥\(rating.minimumRating)★")
            case .exact: parts.append(rating.exactRatings.sorted().map { "\($0)★" }.joined(separator: ", "))
            }
        }
        parts += filter.pickFlags.map(\.displayName).sorted()
        parts += filter.colorLabels.map(\.displayName).sorted()
        parts += filter.mediaTypes.map(\.displayName).sorted()
        parts += filter.cameraModels.sorted()
        parts += filter.lensModels.sorted()
        parts += filter.syncStates.map(\.displayName).sorted()
        return parts.joined(separator: " · ")
    }
}

struct ViewerTitle: View {
    let session: CullingSession

    var body: some View {
        if let item = session.selectedItem {
            // The EXIF cache publishes indexing progress in batches.
            let _ = session.indexedExifCount
            VStack(spacing: 1) {
                if let capture = session.captureDate(for: item) {
                    Text(capture, format: .dateTime.month(.wide).day().year())
                        .font(.headline)
                    Text(capture, style: .time)
                        .font(.caption)
                } else {
                    Text(item.displayFileName)
                        .font(.headline)
                    if let index = session.currentSequenceIndex {
                        Text("\(index + 1) of \(session.visibleItems.count)")
                            .font(.caption.monospacedDigit())
                    }
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
    }
}
#endif
