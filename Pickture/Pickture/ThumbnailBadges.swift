import SwiftUI

/// Keep clean photos unobstructed. Only render the corners that have information.
struct ThumbnailBadges: View {
    @Environment(\.colorSchemeContrast) private var contrast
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

    private var hasRatingOrFlag: Bool {
        curation.starRating > 0 || curation.pickFlag != .unflagged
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

    private func ratingIcon(_ name: String, weight: Font.Weight = .regular) -> some View {
        let height: CGFloat = compact ? 15 : 18
        return Image(systemName: name)
            .resizable()
            .fontWeight(weight)
            .scaledToFit()
            .frame(height: height)
            .fixedSize(horizontal: true, vertical: false)
    }

    private var ratingStar: some View {
        // The white star keeps the digit legible even against a white photo.
        ratingIcon("star.fill", weight: .black)
            .overlay {
                Text("\(curation.starRating.value)")
                    .font(.system(size: compact ? 7.5 : 8.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.black)
                    .offset(y: 0.5)
            }
            .compositingGroup()
    }

    private var ratingBadge: some View {
        HStack(spacing: compact ? 2 : 4) {
            if curation.pickFlag == .picked {
                ratingIcon("flag.fill")
            } else if curation.pickFlag == .rejected {
                ratingIcon("xmark.circle.fill")
            }
            if curation.starRating > 0 {
                ratingStar
            }
        }
        .padding([.leading, .bottom], inset)
        .background(alignment: .bottomLeading) {
            // Let the falloff follow the width of the symbols, including a two-part rating.
            EllipticalGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black.opacity(0.8), location: 0.25),
                    .init(color: .black.opacity(0.36), location: 0.52),
                    .init(color: .black.opacity(0.08), location: 0.8),
                    .init(color: .clear, location: 1)
                ],
                center: .bottomLeading, endRadiusFraction: 1
            )
            .opacity(contrast == .increased ? 0.75 : 0.38)
            .frame(height: compact ? 28 : 40)
            .padding(.trailing, compact ? -22 : -40)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: compact ? 1 : 2) {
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
                        .padding(compact ? 1 : 2)
                        .background(.black.opacity(0.58), in: Circle())
                }
            }
            .imageScale(compact ? .small : .medium)
            .padding([.horizontal, .top], inset)
            Spacer(minLength: 0)
            if hasRatingOrFlag || (!compact && curation.colorLabel != .none) {
                HStack(spacing: 0) {
                    if hasRatingOrFlag {
                        ratingBadge
                    }
                    Spacer(minLength: 0)
                    if !compact {
                        colorMarker.padding([.trailing, .bottom], inset)
                    }
                }
            }
        }
        .font(compact ? .caption2.bold() : .caption.bold())
        .dynamicTypeSize(...DynamicTypeSize.large)
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.65)
        .shadow(color: .black.opacity(0.45), radius: 1, y: 0.5)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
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
