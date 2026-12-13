//
//  PicktureApp.swift
//  Pickture
//
//  Created by Vibe Coder on 27.09.26.
//

import SwiftUI
#if os(macOS)
import AppKit

@MainActor
final class PicktureAppDelegate: NSObject, NSApplicationDelegate {
    weak var session: CullingSession?
    private var isCompletingTermination = false
    private var didReplyToTermination = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isCompletingTermination, let session else {
            return .terminateNow
        }
        isCompletingTermination = true

        Task { @MainActor [weak self] in
            await session.flushPendingWrites()
            await session.flushMediaCacheIndex()
            self?.finishTermination(sender)
        }

        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(3))
            self?.finishTermination(sender)
        }

        return .terminateLater
    }

    private func finishTermination(_ sender: NSApplication) {
        guard !didReplyToTermination else { return }
        didReplyToTermination = true
        sender.reply(toApplicationShouldTerminate: true)
    }
}
#endif

@main
struct PicktureApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(PicktureAppDelegate.self) private var appDelegate
    #endif
    @State private var session = CullingSession()
    @State private var openFolderRequestID = 0
    @State private var closeFolderRequestID = 0
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(
                session: session,
                openFolderRequestID: openFolderRequestID,
                closeFolderRequestID: closeFolderRequestID
            )
            .onAppear {
                #if os(macOS)
                appDelegate.session = session
                #endif
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background {
                    Task {
                        await session.flushPendingWrites()
                        await session.flushMediaCacheIndex()
                    }
                }
            }
        }
        .commands {
            PicktureCommands(
                session: session,
                onOpenFolder: { openFolderRequestID += 1 },
                onCloseFolder: { closeFolderRequestID += 1 }
            )
        }
        #if os(macOS)
        Settings {
            SettingsSheetView(session: session, showsDismissButton: false)
        }
        #endif
    }
}
