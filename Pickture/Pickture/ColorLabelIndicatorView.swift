import SwiftUI

/// Renders a ColorLabel marker that pairs color with a text monogram when Differentiate Without Color is enabled.
struct ColorLabelIndicatorView: View {
    let label: ColorLabel
    var diameter: CGFloat = 10
    var showEmptyAsTagIcon: Bool = true
    var strokeColor: Color = .primary.opacity(0.25)
    var strokeLineWidth: CGFloat = 0.5
    var showMonogramInline: Bool = false

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        Group {
            if label == .none {
                if showEmptyAsTagIcon {
                    Image(systemName: "tag")
                        .font(.caption2)
                        .foregroundStyle(.secondary.opacity(0.65))
                } else {
                    Circle()
                        .fill(Color.secondary.opacity(0.3))
                        .frame(width: diameter, height: diameter)
                        .overlay(
                            Circle()
                                .strokeBorder(strokeColor, lineWidth: strokeLineWidth)
                        )
                }
            } else if differentiateWithoutColor && !showMonogramInline {
                Text(label.shortBadgeText)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(label == .yellow ? .black : .white)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, diameter >= 16 ? 5 : 4)
                    .padding(.vertical, 1)
                    .background(label.displayColor, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(strokeColor, lineWidth: strokeLineWidth)
                    )
            } else {
                HStack(spacing: 4) {
                    Circle()
                        .fill(label.displayColor)
                        .frame(width: diameter, height: diameter)
                        .overlay(
                            Circle()
                                .strokeBorder(strokeColor, lineWidth: strokeLineWidth)
                        )
                    if differentiateWithoutColor && showMonogramInline {
                        Text(label.shortBadgeText)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }
}
