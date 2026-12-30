import SwiftUI

struct RatingStars: View {
    let rating: StarRating
    let inGrid: Bool
    let onSelect: (StarRating) -> Void

    var body: some View {
        ForEach(1...5, id: \.self) { star in
            let active = star <= rating.value
            let selected = star == rating.value
            Button {
                onSelect(StarRating(star))
            } label: {
                Image(systemName: active ? "star.fill" : "star")
                    .font(inGrid ? .caption2 : .subheadline)
                    #if os(iOS)
                    .foregroundStyle(active ? (inGrid ? Color.yellow : .orange) : Color.primary.opacity(0.62))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    #else
                    .foregroundStyle(active ? Color.yellow : Color.primary.opacity(0.55))
                    #endif
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(star) Star\(star == 1 ? "" : "s")")
            .accessibilityValue(selected ? "Selected" : "")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help("Set Rating \(star) (\(star))")
        }
    }
}

struct CurationFlagButton: View {
    let flag: PickFlag
    let selection: PickFlag
    let inGrid: Bool
    let action: () -> Void

    private var selected: Bool { selection == flag }

    private var presentation: (symbol: String, color: Color, label: LocalizedStringKey, help: LocalizedStringKey) {
        switch flag {
        case .picked:
            (inGrid && !selected ? "flag" : "flag.fill", .green, "Picked", "Pick (P or +)")
        case .unflagged:
            ("flag.slash", .secondary, "Unflagged", "Unflag (U)")
        case .rejected:
            (inGrid ? (selected ? "xmark.circle.fill" : "xmark.circle") : "xmark", .red, "Rejected", "Reject (X or -)")
        }
    }

    var body: some View {
        let style = presentation
        Button(action: action) {
            Image(systemName: style.symbol)
                .foregroundStyle(selected ? (inGrid ? style.color : .white) : Color.primary.opacity(0.62))
                .padding(inGrid ? 0 : 6)
                .background(selected && !inGrid ? style.color : .clear, in: Circle())
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                #endif
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(style.label))
        .accessibilityValue(selected ? "Selected" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(style.help)
    }
}
