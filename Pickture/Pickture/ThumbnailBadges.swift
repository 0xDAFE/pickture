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

    private var starHeight: CGFloat { compact ? 15 : 16 }
    private var symbolHeight: CGFloat { compact ? 7 : 9.5 }
    private var circleDiameter: CGFloat { compact ? 8 : 12 }
    // The fabric occupies about five sevenths of flag.fill's height above the pole.
    private var flagHeight: CGFloat { symbolHeight * 1.4 }

    // Reserve the same space at each corner so differently shaped symbols share center lines.
    private var cornerWidth: CGFloat { starHeight + 1 }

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
            .frame(width: cornerWidth, height: starHeight)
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

    private func cornerSymbol(_ name: String, height: CGFloat) -> some View {
        Image(systemName: name)
            .resizable()
            .fontWeight(.regular)
            .scaledToFit()
            .frame(width: cornerWidth, height: height)
            .frame(height: starHeight)
    }

    private var ratingStar: some View {
        Image(systemName: "star.fill")
            .resizable()
            .fontWeight(.black)
            .scaledToFit()
            .frame(width: cornerWidth, height: starHeight)
            .overlay {
                Text("\(curation.starRating.value)")
                    .font(.system(size: compact ? 7.5 : 8, weight: .bold, design: .rounded))
                    .offset(y: 0.5)
                    .blendMode(.destinationOut)
            }
            // Punch through the star only, leaving the underlying photo and fade intact.
            .compositingGroup()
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

    private func cornerFade(center: UnitPoint) -> some View {
        EllipticalGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black.opacity(0.8), location: 0.25),
                .init(color: .black.opacity(0.36), location: 0.52),
                .init(color: .black.opacity(0.08), location: 0.8),
                .init(color: .clear, location: 1)
            ],
            center: center, endRadiusFraction: 1
        )
        .opacity(contrast == .increased ? 0.75 : 0.38)
        .frame(width: compact ? 30 : 60, height: compact ? 28 : 40)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if item.kind == .video {
                    cornerSymbol("video.fill", height: symbolHeight)
                } else if item.isMediaPair {
                    #if os(iOS)
                    if compact {
                        cornerSymbol("square.on.square", height: symbolHeight)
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
                    syncBadge.frame(width: cornerWidth, height: starHeight)
                }
                colorMarker
            }
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                if curation.pickFlag == .picked {
                    cornerSymbol("flag.fill", height: flagHeight)
                } else if curation.pickFlag == .rejected {
                    cornerSymbol("xmark.circle.fill", height: circleDiameter)
                }
                Spacer(minLength: 0)
                if curation.starRating > 0 {
                    ratingStar
                }
            }
        }
        .padding(inset)
        .background(alignment: .bottomLeading) {
            if curation.pickFlag != .unflagged {
                cornerFade(center: .bottomLeading)
            }
        }
        .background(alignment: .bottomTrailing) {
            if curation.starRating > 0 {
                cornerFade(center: .bottomTrailing)
            }
        }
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
