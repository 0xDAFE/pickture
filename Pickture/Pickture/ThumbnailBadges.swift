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
    private var hasCuration: Bool {
        curation.starRating > 0 || curation.pickFlag != .unflagged || curation.colorLabel != .none
    }

    @ViewBuilder
    private var colorMarker: some View {
        if curation.colorLabel != .none {
            ColorLabelIndicatorView(
                label: curation.colorLabel,
                diameter: compact ? 8 : 12,
                strokeColor: .white,
                strokeLineWidth: 1
            )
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

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                if item.kind == .video {
                    Image(systemName: "video.fill")
                } else if item.isMediaPair {
                    #if os(iOS)
                    if compact {
                        Image(systemName: "square.on.square")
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
                // Leave the full bottom row for the flag and rating in small thumbnails.
                if compact { colorMarker }
                if syncState != .synced {
                    Image(systemName: SyncStateBadgeView.symbolName(for: syncState))
                        .foregroundStyle(syncState == .syncError ? .red : syncState == .loading ? .white : .orange)
                        .padding(2)
                        .background(.black.opacity(0.58), in: Circle())
                }
            }
            Spacer(minLength: 0)
            if hasCuration {
                HStack(spacing: 0) {
                    if curation.pickFlag != .unflagged || curation.starRating > 0 {
                        HStack(spacing: compact ? 2 : 4) {
                            if curation.pickFlag == .picked {
                                Image(systemName: "flag.fill")
                            } else if curation.pickFlag == .rejected {
                                Image(systemName: "xmark.circle.fill")
                            }
                            if curation.starRating > 0 {
                                HStack(spacing: 1) {
                                    Image(systemName: "star.fill")
                                    Text("\(curation.starRating.value)")
                                        .monospacedDigit()
                                        .fixedSize()
                                }
                            }
                        }
                        .imageScale(compact ? .small : .medium)
                        .padding(.horizontal, compact ? 2 : 5)
                        .padding(.vertical, compact ? 1 : 3)
                        .background(.black, in: RoundedRectangle(cornerRadius: compact ? 3 : 5))
                    }
                    Spacer(minLength: 0)
                    if !compact { colorMarker }
                }
            }
        }
        .font(compact ? .caption2.bold() : .caption.bold())
        .dynamicTypeSize(...DynamicTypeSize.large)
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.65)
        .shadow(color: .black.opacity(0.55), radius: 1.5, y: 1)
        .padding(compact ? 3 : 7)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct FilmstripThumbnail: View {
    let item: MediaItem
    let curation: CurationMetadata
    let syncState: SyncState
    let isSelected: Bool
    let position: FilmstripDockPosition
    let image: CGImage?

    let size: CGSize

    static func scrubberSize(for position: FilmstripDockPosition) -> CGSize {
        position == .bottom ? CGSize(width: 44, height: 44) : CGSize(width: 72, height: 58)
    }

    var body: some View {
        #if os(iOS)
        let bounds = CGSize(
            width: position == .right && !isSelected ? size.width - 12 : size.width,
            height: position == .bottom && !isSelected ? size.height - 6 : size.height
        )
        #else
        let bounds = size
        #endif
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        Rectangle()
            .fill(.quaternary)
            .frame(width: bounds.width, height: bounds.height)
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
                ThumbnailBadges(item: item, curation: curation, syncState: syncState, size: bounds)
            }
            .clipShape(shape)
            .overlay {
                if isSelected {
                    shape.strokeBorder(.white, lineWidth: 3)
                    shape.strokeBorder(.tint, lineWidth: 2)
                }
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
    }
}
