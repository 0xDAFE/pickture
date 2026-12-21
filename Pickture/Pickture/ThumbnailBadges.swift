import SwiftUI

/// Keep clean photos unobstructed. Only render the corners that have information.
struct ThumbnailBadges: View {
    let item: MediaItem
    let curation: CurationMetadata
    let syncState: SyncState
    let size: CGSize

    private var compact: Bool { size.width < 90 || size.height < 80 }
    private var hasCuration: Bool {
        curation.starRating > 0 || curation.pickFlag != .unflagged || curation.colorLabel != .none
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                if item.kind == .video {
                    Image(systemName: "video.fill")
                } else if item.isMediaPair {
                    if compact {
                        Image(systemName: "square.on.square")
                    } else {
                        Text(item.badgeText)
                            .font(.caption2.bold())
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 4))
                    }
                } else if item.hasRAWFile && !compact {
                    Text("RAW")
                }
                Spacer(minLength: 0)
                if syncState != .synced {
                    Image(systemName: SyncStateBadgeView.symbolName(for: syncState))
                        .foregroundStyle(syncState == .syncError ? .red : syncState == .loading ? .white : .orange)
                        .padding(2)
                        .background(.black.opacity(0.58), in: Circle())
                }
            }
            Spacer(minLength: 0)
            if hasCuration {
                HStack(spacing: compact ? 2 : 5) {
                    if curation.pickFlag == .picked {
                        Image(systemName: "flag.fill")
                    } else if curation.pickFlag == .rejected {
                        Image(systemName: "xmark.circle.fill")
                    }
                    if curation.starRating > 0 {
                        HStack(spacing: 1) {
                            Image(systemName: "star.fill")
                            Text("\(curation.starRating.value)")
                        }
                    }
                    Spacer(minLength: 0)
                    if curation.colorLabel != .none {
                        ColorLabelIndicatorView(
                            label: curation.colorLabel,
                            diameter: compact ? 8 : 12,
                            strokeColor: .white,
                            strokeLineWidth: 1
                        )
                    }
                }
                .background {
                    LinearGradient(colors: [.clear, .black.opacity(0.58)], startPoint: .top, endPoint: .bottom)
                        .padding(.horizontal, -8)
                        .padding(.bottom, -8)
                        .padding(.top, -12)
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
