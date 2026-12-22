//
//  PicktureApp.swift
//  Pickture
//
//  Created by Vibe Coder on 27.09.26.
//

import Foundation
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
#if canImport(UIKit)
import UIKit
#endif

@main
struct PicktureApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(PicktureAppDelegate.self) private var appDelegate
    #endif
    @State private var session: CullingSession = {
        #if DEBUG && targetEnvironment(simulator)
        if let root = Self.testRoot {
            return CullingSession(storageRootURL: root.appending(path: "Storage"))
        }
        #endif
        return CullingSession()
    }()
    @State private var openFolderRequestID = 0
    @State private var closeFolderRequestID = 0
    @Environment(\.scenePhase) private var scenePhase

    #if DEBUG && targetEnvironment(simulator)
    static var testRoot: URL? {
        ProcessInfo.processInfo.environment["PICKTURE_UI_TEST_ROOT"].map { URL(filePath: $0) }
    }
    #endif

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
                    Self.handleBackgroundTransition(session: session)
                }
            }
            #if canImport(UIKit)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                Self.handleMemoryWarning(session: session)
            }
            #endif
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

    @MainActor
    static func handleBackgroundTransition(session: CullingSession) {
        DecodedImageCache.shared.clear()
        MetalDownsampler.clearCaches()
        session.purgeTransientMemory(includingDisplayedImage: true)
        Task {
            await session.flushPendingWrites()
            await session.flushMediaCacheIndex()
        }
    }

    @MainActor
    static func handleMemoryWarning(session: CullingSession) {
        DirectoryListingCache.shared.clear()
        DecodedImageCache.shared.clear()
        MetalDownsampler.clearCaches()
        session.purgeTransientMemory()
    }
}
