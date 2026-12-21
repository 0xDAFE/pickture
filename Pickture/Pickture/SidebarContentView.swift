import SwiftUI

struct SidebarContentView: View {
    let isCompactWorkspace: Bool
    @Bindable var session: CullingSession
    @Binding var isFolderImporterPresented: Bool
    @Binding var isSettingsPresented: Bool
    let onReturnToWorkspace: () -> Void
    let onCloseFolder: () -> Void
    let onReopenRecentFolder: (RecentFolder) -> Void

    init(
        session: CullingSession,
        isCompactWorkspace: Bool = false,
        isFolderImporterPresented: Binding<Bool> = .constant(false),
        isSettingsPresented: Binding<Bool> = .constant(false),
        onReturnToWorkspace: @escaping () -> Void = {},
        onCloseFolder: @escaping () -> Void = {},
        onReopenRecentFolder: @escaping (RecentFolder) -> Void = { _ in }
    ) {
        self.session = session
        self.isCompactWorkspace = isCompactWorkspace
        self._isFolderImporterPresented = isFolderImporterPresented
        self._isSettingsPresented = isSettingsPresented
        self.onReturnToWorkspace = onReturnToWorkspace
        self.onCloseFolder = onCloseFolder
        self.onReopenRecentFolder = onReopenRecentFolder
    }

    private var showsLanding: Bool {
        #if os(iOS)
        isCompactWorkspace && session.currentFolderURL == nil
        #else
        false
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceErrorBanner(session: session)

            #if os(iOS)
            if showsLanding {
                FolderLandingView(
                    session: session,
                    isFolderImporterPresented: $isFolderImporterPresented,
                    onReopenRecentFolder: onReopenRecentFolder
                )
            } else {
                folders
            }
            #else
            folders
            #endif
        }
        .navigationTitle(showsLanding ? "" : "Pickture")
        #if os(iOS)
        .toolbarTitleDisplayMode(showsLanding ? .inline : .automatic)
        .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 380)
        #else
        .navigationSplitViewColumnWidth(min: 220, ideal: 245, max: 320)
        #endif
        .onChange(of: session.lastErrorMessage) { _, newMessage in
            if let newMessage, !newMessage.isEmpty {
                AccessibilityNotification.Announcement(newMessage).post()
            }
        }
        #if os(iOS)
        .toolbar {
            if isCompactWorkspace || session.currentFolderURL != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape") {
                        isSettingsPresented = true
                    }
                    .help("Open Pickture Settings")
                }
            }
        }
        #endif
    }

    private var folders: some View {
        List {
            if let folderURL = session.currentFolderURL {
                #if os(iOS)
                Section("Current Folder") {
                    Button(action: onReturnToWorkspace) {
                        HStack(spacing: 12) {
                            Image(systemName: "photo.stack.fill")
                                .font(.title2)
                                .foregroundStyle(.tint)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(folderURL.lastPathComponent)
                                    .font(.headline)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(ContentView.navigationSubtitle(for: session))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.forward")
                                .font(.caption.bold())
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(session.viewMode == .grid ? "Return to Grid" : "Return to Filmstrip")
                    Button("Close Folder", systemImage: "xmark.circle", role: .destructive, action: onCloseFolder)
                }
                #else
                Section("Active Workspace") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill.badge.gearshape")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(folderURL.lastPathComponent)
                                    .font(.headline)
                                    .lineLimit(1)
                                Text("\(session.items.count) \(session.items.count == 1 ? "Item" : "Items")")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)

                        Button(action: onReturnToWorkspace) {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.right.circle")
                                Text(session.viewMode == .filmstrip ? "Return to Filmstrip" : "Return to Grid")
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.regular)

                        Button(role: .destructive) {
                            onCloseFolder()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "xmark.circle")
                                Text("Close Folder")
                            }
                            .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .buttonStyle(.bordered)
                        .tint(.red)
                        .controlSize(.regular)
                    }
                    .padding(.vertical, 4)
                }
                #endif
            }

            Section("Folder") {
                Button {
                    isFolderImporterPresented = true
                } label: {
                    Label("Open Folder…", systemImage: "folder.badge.plus")
                }

                Toggle("Include Subfolders", isOn: $session.isRecursiveSubfolderMode)
            }

            Section("Recent Folders") {
                if session.recentFolders.isEmpty {
                    Text("No recent folders yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(session.recentFolders) { recent in
                        #if os(iOS)
                        RecentFolderRow(
                            folder: recent,
                            open: { onReopenRecentFolder(recent) },
                            remove: { session.removeRecentFolder(recent) }
                        )
                        .swipeActions {
                            Button("Remove", role: .destructive) {
                                session.removeRecentFolder(recent)
                            }
                        }
                        #else
                        HStack {
                            Button {
                                onReopenRecentFolder(recent)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "folder.fill")
                                            .foregroundStyle(Color.accentColor)
                                            .accessibilityHidden(true)
                                        Text(recent.name)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                    }
                                    Text(recent.displayPath)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Opens this folder")

                            Button {
                                session.removeRecentFolder(recent)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.tertiary)
                                    .frame(minWidth: 24, minHeight: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(recent.name) from Recent Folders")
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button("Remove", role: .destructive) {
                                session.removeRecentFolder(recent)
                            }
                        }
                        #endif
                    }
                }
            }
        }
    }
}

struct WorkspaceErrorBanner: View {
    let session: CullingSession

    var body: some View {
        if let errorMessage = session.lastErrorMessage {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(errorMessage)
                    .font(.caption)
                Spacer()
                Button("Dismiss") {
                    session.lastErrorMessage = nil
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.orange.opacity(0.15))
        }
    }
}
