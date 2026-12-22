#if os(iOS)
import SwiftUI

/// Shared by the compact opening screen and the empty detail column on iPad.
struct FolderLandingView: View {
    @Bindable var session: CullingSession
    var showsRecents = true
    @Binding var isFolderImporterPresented: Bool
    let onReopenRecentFolder: (RecentFolder) -> Void

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        GeometryReader { geometry in
            let hasRecents = showsRecents && !session.recentFolders.isEmpty
            let compact = hasRecents || verticalSizeClass == .compact || dynamicTypeSize.isAccessibilitySize
            ScrollView {
                VStack(spacing: 32) {
                    VStack(spacing: compact ? 18 : 28) {
                        WelcomePrints()
                            .frame(maxWidth: compact ? 200 : 286)
                        VStack(spacing: 8) {
                            Text("Pickture")
                                .font(.largeTitle.bold())
                                .accessibilityAddTraits(.isHeader)
                            Text("Browse and rate photos and videos from a folder, memory card, or server.")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: 340)
                        }
                        VStack(spacing: 16) {
                            Button {
                                isFolderImporterPresented = true
                            } label: {
                                Label("Open Folder", systemImage: "folder")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity, minHeight: 26)
                            }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.large)
                            .accessibilityIdentifier("OpenFolder")
                            Toggle("Include Subfolders", isOn: $session.isRecursiveSubfolderMode)
                                .font(.subheadline)
                                .padding(.horizontal, 10)
                        }
                        .frame(maxWidth: 280)
                    }
                    if hasRecents {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Recent Folders")
                                .font(.title2.bold())
                                .accessibilityAddTraits(.isHeader)
                            ForEach(session.recentFolders) { folder in
                                RecentFolderRow(
                                    folder: folder,
                                    open: { onReopenRecentFolder(folder) },
                                    remove: { session.removeRecentFolder(folder) }
                                )
                                .overlay(alignment: .bottom) {
                                    Divider().padding(.leading, 48)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, compact ? 20 : 32)
                .frame(maxWidth: 540)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

private struct WelcomePrints: View {
    var body: some View {
        Color.clear
            .aspectRatio(1.6, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let width = proxy.size.width * 0.4
                    ZStack {
                        printView(width, panel: -1)
                        printView(width, panel: 1)
                        printView(width, panel: 0)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .accessibilityHidden(true)
    }

    // Each third of the same contact sheet is one print.
    private func printView(_ width: CGFloat, panel: CGFloat) -> some View {
        let step = width * 1.025
        let frame = RoundedRectangle(cornerRadius: width * 0.12, style: .continuous)
        return Image("Welcome")
            .resizable()
            .frame(width: step * 3, height: step * 2)
            .offset(x: -panel * step)
            .frame(width: width, height: width * 1.23)
            .clipShape(frame)
            .overlay { frame.strokeBorder(.white, lineWidth: width * 0.026) }
            .shadow(color: .black.opacity(0.16), radius: width * 0.07, y: width * 0.045)
            .rotationEffect(.degrees(12 * panel))
            .offset(x: width * 0.63 * panel, y: panel == 0 ? -width * 0.04 : width * 0.035)
    }
}

struct RecentFolderRow: View {
    let folder: RecentFolder
    let open: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: open) {
                HStack(spacing: 12) {
                    Image(systemName: "folder.fill")
                        .font(.title)
                        .foregroundStyle(.tint)
                        .frame(width: 36)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(folder.name)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(folder.displayPath)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens this folder")
            .contextMenu {
                Button("Open Folder", systemImage: "folder", action: open)
                removeButton
            }
            Menu {
                removeButton
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Options for \(folder.name)")
        }
    }

    private var removeButton: some View {
        Button("Remove from Recents", systemImage: "minus.circle", role: .destructive, action: remove)
    }
}
#endif
