import SwiftUI

struct PicktureCommands: Commands {
    let session: CullingSession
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

        CommandGroup(replacing: .undoRedo) {
            Button("Undo Swipe") {
                session.undoLastSwipe()
            }
            .keyboardShortcut("z", modifiers: .command)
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

            Button("Toggle Preview Source") {
                session.togglePreviewSource()
            }
            .keyboardShortcut("j", modifiers: [.command, .option])
            .disabled(session.currentFolderURL == nil)

            Divider()

            Toggle(
                "Include Subfolders",
                isOn: Binding(
                    get: { session.isRecursiveSubfolderMode },
                    set: { session.isRecursiveSubfolderMode = $0 }
                )
            )

            Picker(
                "Filmstrip Dock Position",
                selection: Binding(
                    get: { session.filmstripDockPosition },
                    set: { session.setFilmstripDockPosition($0) }
                )
            ) {
                Text("Bottom").tag(FilmstripDockPosition.bottom)
                Text("Right").tag(FilmstripDockPosition.right)
            }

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

            Toggle(
                "Auto-Advance",
                isOn: Binding(
                    get: { session.isAutoAdvanceEnabled },
                    set: { session.setAutoAdvance($0) }
                )
            )
            .keyboardShortcut("a", modifiers: [.command, .option])

            Toggle(
                "Swipe Culling",
                isOn: Binding(
                    get: { session.isSwipeModeEnabled },
                    set: { session.setSwipeMode($0) }
                )
            )

            Toggle(
                "Edge Tap Navigation",
                isOn: Binding(
                    get: { session.isBorderTapNavigationEnabled },
                    set: { session.isBorderTapNavigationEnabled = $0 }
                )
            )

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
