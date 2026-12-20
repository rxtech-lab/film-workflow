import AppKit

/// Finder integration and shutdown. Everything else stays in SwiftUI.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // The listener belongs to the application, even when no scene is open.
        if NSClassFromString("XCTestCase") == nil {
            MCPServer.shared.bootstrap()
        }
        #if DEBUG
        Task { @MainActor in await RemotionFootageUITestFixture.openIfRequested() }
        BroadcastUITestFixture.openIfRequested()
        TimelineTrackUITestFixture.openIfRequested()
        NarrativeCaptionUITestFixture.openIfRequested()
        CaptionPerformanceUITestFixture.openIfRequested()
        StillPreviewUITestFixture.openIfRequested()
        LibrarySelectionUITestFixture.openIfRequested()
        #endif
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if AuthSessionBridge.handles(url) {
                AuthSessionBridge.handle(url)
            } else {
                ProjectDocumentController.shared.requestOpen(url)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        ProjectDocumentController.shared.saveAll()
        // The worker also exits on its own when this process disappears; this
        // just stops it promptly. Restart settings stay on the project.
        LocalVideoGenerationQueue.shared.cancelAll()
        #if os(macOS)
        Task { @MainActor in
            for document in ProjectDocumentController.shared.openDocuments {
                await document.broadcastDesk?.close()
            }
            if RecordingSession.shared.isActive { await RecordingSession.shared.stop() }
            RemotionProjectWatcher.stopAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
        #else
        return .terminateNow
        #endif
    }
}
