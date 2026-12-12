import SwiftUI

struct EmptyWorkspaceView: View {
    let session: CullingSession?
    var explicitRecentFolders: [RecentFolder]?
    @Binding var isFolderImporterPresented: Bool
    let onReopenRecentFolder: (RecentFolder) -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var heroIconSize: CGFloat = 48
    @State private var hoveredFolderID: String?

    init(
        session: CullingSession,
        isFolderImporterPresented: Binding<Bool> = .constant(false),
        onReopenRecentFolder: @escaping (RecentFolder) -> Void = { _ in }
    ) {
        self.session = session
        self.explicitRecentFolders = nil
        self._isFolderImporterPresented = isFolderImporterPresented
        self.onReopenRecentFolder = onReopenRecentFolder
    }

    init(
        recentFolders: [RecentFolder],
        isFolderImporterPresented: Binding<Bool> = .constant(false),
        onReopenRecentFolder: @escaping (RecentFolder) -> Void = { _ in }
    ) {
        self.session = nil
        self.explicitRecentFolders = recentFolders
        self._isFolderImporterPresented = isFolderImporterPresented
        self.onReopenRecentFolder = onReopenRecentFolder
    }

    var recentFolders: [RecentFolder] {
        explicitRecentFolders ?? session?.recentFolders ?? []
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 10) {
                    Image(systemName: "photo.stack.fill")
                        .font(.system(size: min(heroIconSize, 88)))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text("Open a Folder to Start Culling")
                        .font(.title2.weight(.semibold))
                    Text("Choose a local folder, SD card, or network share (NAS/SMB). Matching RAW and JPEG/HEIC files in the same folder are automatically paired.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 480)
                }
                .padding(.top, 40)

                Button {
                    isFolderImporterPresented = true
                } label: {
                    Label("Open Folder…", systemImage: "folder.badge.plus")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                let folders = recentFolders
                if !folders.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Recent Folders")
                            .font(.headline)
                        ForEach(folders) { recent in
                            Button {
                                onReopenRecentFolder(recent)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.fill")
                                        .font(.title3)
                                        .foregroundStyle(.tint)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(recent.name)
                                            .font(.body.weight(.medium))
                                        Text(recent.displayPath)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                        .accessibilityHidden(true)
                                }
                                .padding(12)
                                .background(
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(
                                            hoveredFolderID == recent.id
                                                ? AnyShapeStyle(.quaternary.opacity(0.7))
                                                : AnyShapeStyle(.quaternary.opacity(0.4))
                                        )
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 10))
                                #if os(iOS)
                                .hoverEffect(.highlight)
                                #endif
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel("\(recent.name), \(recent.displayPath)")
                            .accessibilityHint("Opens this folder")
                            .onHover { hovering in
                                if hovering {
                                    hoveredFolderID = recent.id
                                } else if hoveredFolderID == recent.id {
                                    hoveredFolderID = nil
                                }
                            }
                        }
                    }
                    .frame(maxWidth: 500)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity)
        }
    }
}
