import SwiftUI

/// Keep clean photos unobstructed. Only render the corners that have information.
struct ThumbnailBadges: View {
    let item: MediaItem
    let curation: CurationMetadata
    let syncState: SyncState
    let size: CGSize

    private var compact: Bool {
        #if os(macOS)
        size.width < 70
        #else
        size.width < 90 || size.height < 80
        #endif
    }

    private var inset: CGFloat { compact ? 3 : 7 }

    private var cornerHeight: CGFloat { compact ? 15 : 16 }
    private var symbolHeight: CGFloat { compact ? 7 : 9.5 }
    private var circleDiameter: CGFloat { compact ? 8 : 12 }
    // Keep the top row aligned across different media types.
    private var cornerWidth: CGFloat { cornerHeight + 1 }

    private var centerSyncBadge: Bool { compact && curation.colorLabel != .none }

    @ViewBuilder
    private var colorMarker: some View {
        if curation.colorLabel != .none {
            ColorLabelIndicatorView(
                label: curation.colorLabel,
                diameter: circleDiameter,
                strokeColor: .white,
                strokeLineWidth: 1
            )
            .frame(width: cornerWidth, height: cornerHeight)
        }
    }

    private var pairBadge: some View {
        Text(item.badgeText)
            .font(.caption2.bold())
            .minimumScaleFactor(0.55)
            .padding(.horizontal, compact ? 2 : 4)
            .padding(.vertical, 2)
            .background(.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 4))
    }

    private func cornerSymbol(_ name: String) -> some View {
        Image(systemName: name)
            .resizable()
            .fontWeight(.regular)
            .scaledToFit()
            .frame(width: cornerWidth, height: symbolHeight)
            .frame(height: cornerHeight)
    }

    private var syncBadge: some View {
        Image(systemName: SyncStateBadgeView.symbolName(for: syncState))
            .resizable()
            .scaledToFit()
            .frame(width: compact ? 8 : 12, height: compact ? 8 : 12)
            .foregroundStyle(syncState == .syncError ? .red : syncState == .loading ? .white : .orange)
            .padding(compact ? 1 : 2)
            .background(.black.opacity(0.58), in: Circle())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                if item.kind == .video {
                    cornerSymbol("video.fill")
                } else if item.isMediaPair {
                    #if os(iOS)
                    if compact {
                        cornerSymbol("square.on.square")
                    } else {
                        pairBadge
                    }
                    #else
                    pairBadge
                    #endif
                } else if item.hasRAWFile && !compact {
                    Text("RAW")
                }
                Spacer(minLength: 0)
                    .overlay {
                        // Keep both corners anchored even on a 43-point thumbnail.
                        if centerSyncBadge && syncState != .synced {
                            syncBadge
                        }
                    }
                if !centerSyncBadge && syncState != .synced {
                    syncBadge.frame(width: cornerWidth, height: cornerHeight)
                }
                colorMarker
            }
            Spacer(minLength: 0)
            ThumbnailStatusPill(curation: curation, compact: compact)
        }
        .padding(inset)
        .font(compact ? .caption2.bold() : .caption.bold())
        .dynamicTypeSize(...DynamicTypeSize.large)
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.65)
        .shadow(color: .black.opacity(0.45), radius: 1, y: 0.5)
        .environment(\.layoutDirection, .leftToRight)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A read-only status label. The parent thumbnail exposes the same values to VoiceOver.
private struct ThumbnailStatusPill: View {
    let curation: CurationMetadata
    let compact: Bool

    private var height: CGFloat { compact ? 16 : 20 }
    private var symbolSize: CGFloat { compact ? 8 : 11 }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .resizable()
            .scaledToFit()
            .frame(width: symbolSize, height: symbolSize)
    }

    var body: some View {
        let hasDecision = curation.pickFlag != .unflagged
        let hasRating = curation.starRating > 0
        if hasDecision || hasRating {
            HStack(spacing: compact ? 2 : 4) {
                if hasDecision {
                    symbol(curation.pickFlag == .picked ? "flag.fill" : "xmark.circle.fill")
                }
                if hasDecision && hasRating {
                    Rectangle()
                        .fill(.white.opacity(0.45))
                        .frame(width: 1, height: compact ? 8 : 11)
                }
                if hasRating {
                    HStack(spacing: 1) {
                        Text("\(curation.starRating.value)")
                            .font(.system(compact ? .caption2 : .footnote, design: .rounded, weight: .bold))
                            .monospacedDigit()
                            .fixedSize()
                        symbol("star.fill")
                    }
                }
            }
            .fontWeight(.semibold)
            .padding(.horizontal, hasRating ? (compact ? 3 : 6) : 0)
            .frame(minWidth: height, minHeight: height)
            .background(.black, in: Capsule())
            .overlay {
                Capsule().strokeBorder(.white.opacity(0.22), lineWidth: 0.5)
            }
            .compositingGroup()
        }
    }
}

struct FilmstripThumbnail: View {
    let item: MediaItem
    let curation: CurationMetadata
    let syncState: SyncState
    let image: CGImage?
    let size: CGSize

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        Rectangle()
            .fill(.quaternary)
            .frame(width: size.width, height: size.height)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        #if os(iOS)
                        .scaledToFill()
                        #else
                        .scaledToFit()
                        #endif
                } else {
                    Image(systemName: item.kind == .video ? "video" : "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .overlay {
                ThumbnailBadges(item: item, curation: curation, syncState: syncState, size: size)
            }
            .clipShape(shape)
    }
}
