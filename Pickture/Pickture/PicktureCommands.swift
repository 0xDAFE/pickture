import SwiftUI

#if os(iOS)
extension FocusedValues {
    @Entry var isMediaInfoPresented: Binding<Bool>?
}
#endif

struct PicktureCommands: Commands {
    #if os(iOS)
    @FocusedBinding(\.isMediaInfoPresented) private var isMediaInfoPresented: Bool?
    #endif
    @Bindable var session: CullingSession
    let onOpenFolder: () -> Void
    let onCloseFolder: () -> Void

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Open Folder…") {
                onOpenFolder()
            }
            .keyboardShortcut("o", modifiers: .command)

            Button("Refresh Folder") {
                Task {
                    do {
                        try await session.refreshFolder()
                    } catch {
                        session.lastErrorMessage = error.localizedDescription
                    }
                }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(session.currentFolderURL == nil || session.isDiscovering)

            #if os(macOS)
            Button("Close Folder") {
                onCloseFolder()
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
            .disabled(session.currentFolderURL == nil)
            #else
            Button("Close Folder") {
                onCloseFolder()
            }
            .keyboardShortcut("w", modifiers: .command)
            .disabled(session.currentFolderURL == nil)
            #endif
        }

        CommandGroup(after: .undoRedo) {
            Divider()

            Button("Undo Swipe") {
                session.undoLastSwipe()
            }
            .disabled(!session.canUndoSwipe || session.isSearchFieldFocused)
        }

        CommandGroup(after: .textEditing) {
            Button("Filter by Filename…") {
                session.isSearchFieldFocused = true
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(session.currentFolderURL == nil || session.items.isEmpty)
        }

        CommandGroup(after: .toolbar) {
            Button("Grid View") {
                session.setViewMode(.grid)
            }
            .keyboardShortcut("g", modifiers: [.command, .option])
            .disabled(session.currentFolderURL == nil)

            Button("Filmstrip View") {
                session.setViewMode(.filmstrip)
            }
            .keyboardShortcut("e", modifiers: [.command, .option])
            .disabled(session.currentFolderURL == nil)

            #if os(iOS)
            Button(isMediaInfoPresented == true ? "Hide Info" : "Show Info") {
                isMediaInfoPresented?.toggle()
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(isMediaInfoPresented == nil || session.isSearchFieldFocused)
            #endif

            Button("Toggle Preview Source") {
                session.togglePreviewSource()
            }
            .keyboardShortcut("j", modifiers: [.command, .option])
            .disabled(session.currentFolderURL == nil)

            Button("Reset Zoom") {
                session.clearZoomLock()
            }
            .keyboardShortcut("0", modifiers: [.command, .option])
            .disabled(session.viewMode != .filmstrip || !session.isZoomLocked)

            Divider()

            Toggle("Include Subfolders", isOn: $session.isRecursiveSubfolderMode)

            FilmstripDockPicker(session: session)

            Divider()

            Button("Reset Filters") {
                session.resetFilters()
            }
            .disabled(!session.filterCriteria.isActive)
        }

        CommandMenu("Curation") {
            Button("Pick") {
                applyCuration(.setPickFlag(.picked))
            }
            .keyboardShortcut("p", modifiers: [.command, .option])
            .disabled(session.selectedItem == nil)

            Button("Reject") {
                applyCuration(.setPickFlag(.rejected))
            }
            .keyboardShortcut("x", modifiers: [.command, .option])
            .disabled(session.selectedItem == nil)

            Button("Unflag") {
                applyCuration(.setPickFlag(.unflagged))
            }
            .keyboardShortcut("u", modifiers: [.command, .option])
            .disabled(session.selectedItem == nil)

            Divider()

            Menu("Rating") {
                Button("Clear Rating") {
                    applyCuration(.setStarRating(0))
                }
                .keyboardShortcut("0", modifiers: .command)

                Button("1 Star") {
                    applyCuration(.setStarRating(1))
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("2 Stars") {
                    applyCuration(.setStarRating(2))
                }
                .keyboardShortcut("2", modifiers: .command)

                Button("3 Stars") {
                    applyCuration(.setStarRating(3))
                }
                .keyboardShortcut("3", modifiers: .command)

                Button("4 Stars") {
                    applyCuration(.setStarRating(4))
                }
                .keyboardShortcut("4", modifiers: .command)

                Button("5 Stars") {
                    applyCuration(.setStarRating(5))
                }
                .keyboardShortcut("5", modifiers: .command)
            }
            .disabled(session.selectedItem == nil)

            Menu("Color Label") {
                Button(ColorLabel.none.displayName) {
                    applyCuration(.setColorLabel(.none))
                }

                Divider()

                Button(ColorLabel.red.displayName) {
                    applyCuration(.setColorLabel(.red))
                }
                .keyboardShortcut("6", modifiers: .command)

                Button(ColorLabel.yellow.displayName) {
                    applyCuration(.setColorLabel(.yellow))
                }
                .keyboardShortcut("7", modifiers: .command)

                Button(ColorLabel.green.displayName) {
                    applyCuration(.setColorLabel(.green))
                }
                .keyboardShortcut("8", modifiers: .command)

                Button(ColorLabel.blue.displayName) {
                    applyCuration(.setColorLabel(.blue))
                }
                .keyboardShortcut("9", modifiers: .command)

                Button(ColorLabel.orange.displayName) {
                    applyCuration(.setColorLabel(.orange))
                }

                Button(ColorLabel.purple.displayName) {
                    applyCuration(.setColorLabel(.purple))
                }

                Button(ColorLabel.grey.displayName) {
                    applyCuration(.setColorLabel(.grey))
                }
            }
            .disabled(session.selectedItem == nil)

            Divider()

            Toggle("Auto-Advance", isOn: $session.isAutoAdvanceEnabled)
                .keyboardShortcut("a", modifiers: [.command, .option])

            Toggle("Swipe Culling", isOn: $session.isSwipeModeEnabled)

            Toggle("Edge Tap Navigation", isOn: $session.isBorderTapNavigationEnabled)

            Divider()

            Button("Previous Item") {
                session.selectPreviousItem()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!session.canSelectPreviousItem)

            Button("Next Item") {
                session.selectNextItem()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!session.canSelectNextItem)
        }
    }

    private func applyCuration(_ action: CurationAction) {
        guard let item = session.selectedItem else { return }
        session.applyCurationAction(action, to: item)
    }
}
