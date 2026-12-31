import SwiftData
import SwiftUI
import TipKit
import VideoEditorCore

@main
struct film_workflowApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var controller = ProjectDocumentController.shared
    /// Read from `body`, not stored: deciding who is new looks at the recent
    /// documents, which need a running application.
    private var setup: SetupStore { .shared }

    #if FINAL_CUT_VALIDATION
    @State private var showingFinalCutValidation = ProcessInfo.processInfo.arguments.contains("-finalCutValidation")
    #endif

    // Held for the lifetime of the app: creating it starts Sparkle's scheduled
    // update check, so the app also updates itself without the menu command.
    private let updateService = UpdateService.shared

    init() {
        FileStorage.ensureDirectories()
        var tipOptions: [Tips.ConfigurationOption] = [
            .displayFrequency(.hourly),
            .datastoreLocation(.applicationDefault),
        ]
        var previewTips = false
        #if DEBUG
        // A fresh, isolated history makes tips reviewable without resetting
        // the user's onboarding progress. Normal UI tests still hide tips.
        previewTips = ProcessInfo.processInfo.arguments.contains("-previewTips")
        if previewTips {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("RxFilm-Tips-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            tipOptions = [.displayFrequency(.immediate), .datastoreLocation(.url(directory))]
        }
        #endif
        try? Tips.configure(tipOptions)
        if ProcessInfo.processInfo.arguments.contains("-uiTesting") && !previewTips {
            Tips.hideAllTipsForTesting()
        }
        // Audio chunks and multipart bodies staged during transcription can be
        // hundreds of megabytes; a crash mid-run would otherwise leak them.
        FileStorage.clearTemp()
        // Thumbnails, waveforms and composition stills persist across launches;
        // keep them bounded, oldest first, off the launch path.
        Task.detached(priority: .background) { RenderDiskCache.prune() }
        // Installed marketplace fonts and effects are process-scoped; both are
        // registered before any editor window can render a caption or open
        // the effects browser.
        MarketplaceFonts.registerInstalled()
        InstalledModifierLoader.reload()
    }

    /// Runs once for the app, independently of the window that starts it.
    /// Skipped under XCTest: the keychain read behind `checkExistingAuth` can
    /// raise a system prompt that stalls the test runner before it connects.
    private static let serviceBootstrap = AppServiceBootstrap()
    private static func bootstrapServices() async {
        guard NSClassFromString("XCTestCase") == nil else { return }
        await serviceBootstrap.run {
            // Provider keys from the bring-your-own-key era: nothing reads
            // them any more, so they should not sit in the Keychain.
            AppConfig.purgeLegacyKeys()
            // `-skipStartupAuth` lets a debug launch skip the keychain read, whose
            // access prompt would otherwise block an unattended run.
            if !ProcessInfo.processInfo.arguments.contains("-skipStartupAuth") {
                await AuthManager.shared.checkExistingAuth()
            }
        }
    }

    var body: some Scene {
        MenuBarExtra("Recording", systemImage: RecordingSession.shared.phase == .paused ? "pause.circle.fill" : "record.circle") {
            RecordingMenuBarControls()
        }

        // One editor window per film. The URL is the scene value so state
        // restoration reopens the same packages.
        WindowGroup(id: EditorWindowID.value, for: URL.self) { $url in
            EditorWindowRoot(documentURL: url)
                .subscriptionGate()
                .signInSheetPresenter()
                .topUpSheetPresenter()
                .whatsNewSheetPresenter(automatically: url != nil)
                .task { await Self.bootstrapServices() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 1400, height: 900)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Film…") {
                    openWindow(id: WelcomeWindowID.value)
                }
                .keyboardShortcut("n", modifiers: .command)
                Button("New Blank Film…") {
                    Task {
                        guard let url = await controller.presentNewPanel() else { return }
                        do {
                            try controller.createDocument(at: url)
                            openWindow(id: EditorWindowID.value, value: url)
                        } catch {
                            NSAlert(error: error).runModal()
                        }
                    }
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("Open…") {
                    Task {
                        guard let url = await controller.presentOpenPanel() else { return }
                        openWindow(id: EditorWindowID.value, value: url)
                    }
                }
                .keyboardShortcut("o", modifiers: .command)
                Menu("Open Recent") {
                    ForEach(controller.recentDocumentURLs, id: \.self) { url in
                        Button(url.deletingPathExtension().lastPathComponent) {
                            openWindow(id: EditorWindowID.value, value: url)
                        }
                    }
                    Divider()
                    Button("Clear Menu") {
                        NSDocumentController.shared.clearRecentDocuments(nil)
                    }
                }
                Divider()
                #if FINAL_CUT_VALIDATION
                Button("Publish Test Clips to Final Cut Pro…") {
                    showingFinalCutValidation = true
                    openWindow(id: WelcomeWindowID.value)
                }
                #endif
                Button("Welcome to FlowcyCut") {
                    openWindow(id: WelcomeWindowID.value)
                }
                Button("Set Up FlowcyCut…") {
                    setup.restart()
                    openWindow(id: WelcomeWindowID.value)
                }
            }
            CommandGroup(after: .appInfo) {
                Button("What's New…") {
                    WhatsNewStore.shared.requestPresentation()
                    if NSApp.keyWindow == nil {
                        openWindow(id: WelcomeWindowID.value)
                    }
                }
                Button("Install Command-Line Tool…") {
                    CommandLineInstaller.present()
                }
                Button("Check for Updates...") {
                    updateService.checkForUpdates()
                }
            }
            CommandGroup(after: .toolbar) {
                Button("Agent") {
                    openWindow(id: AgentWindowID.value)
                }
                .keyboardShortcut("0", modifiers: [.command, .option])
                Button("Marketplace") {
                    openWindow(id: MarketplaceWindowID.value)
                }
                .keyboardShortcut("m", modifiers: [.command, .option])
                Button("Analytics") {
                    openWindow(id: AnalyticsWindowID.value)
                }
                .keyboardShortcut("a", modifiers: [.command, .option])
                Button("Render Queue") {
                    openWindow(id: RenderQueueWindowID.value)
                }
                .keyboardShortcut("q", modifiers: [.command, .option])
            }
            MediaImportCommands()
            AccountCommands()
        }

        WindowGroup("Storyboard", id: StoryboardWindowKey.window, for: StoryboardWindowKey.self) { $key in
            StoryboardWindow(key: key)
                .subscriptionGate()
                .signInSheetPresenter()
                .topUpSheetPresenter()
                .task { await Self.bootstrapServices() }
        }
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 1320, height: 860)

        Window("Welcome to FlowcyCut", id: WelcomeWindowID.value) {
            WelcomeRootView()
                #if FINAL_CUT_VALIDATION
                .sheet(isPresented: $showingFinalCutValidation) { FinalCutValidationSheet() }
                #endif
                .signInSheetPresenter()
                .topUpSheetPresenter()
                .whatsNewSheetPresenter(automatically: !setup.isActive)
                .task { await Self.bootstrapServices() }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultLaunchBehavior(.presented)

        // One agent window for the whole app — a `Window` rather than a
        // `WindowGroup` because there is exactly one of it, so reopening raises
        // the existing window instead of minting another. Threads live in the
        // app-level store; the film they work on is looked up per turn.
        Window("Agent", id: AgentWindowID.value) {
            AgentWindowView()
                .environment(AgentController.shared)
                .subscriptionGate()
                .signInSheetPresenter()
                .topUpSheetPresenter()
                .whatsNewSheetPresenter()
                // Nothing inside the agent window paints a ground of its own,
                // so the window supplies one: a material rather than a solid
                // fill, which is what makes the panel read as glass over
                // whatever is behind it instead of a grey slab.
                .containerBackground(.ultraThinMaterial, for: .window)
        }
        .modelContainer(AppModelContainer.shared)
        .defaultSize(width: 760, height: 720)

        // One marketplace window for the whole app, like the agent window.
        // Installed items are global; "Add to Film" targets the key film.
        Window("Marketplace", id: MarketplaceWindowID.value) {
            MarketplaceWindowView()
                .subscriptionGate()
                .signInSheetPresenter()
                .topUpSheetPresenter()
                .whatsNewSheetPresenter()
        }
        .defaultSize(width: 1160, height: 720)

        // Published videos belong to the account, not to one film.
        Window("Analytics", id: AnalyticsWindowID.value) {
            AnalyticsWindowView()
                .signInSheetPresenter()
                .topUpSheetPresenter()
        }
        .defaultSize(width: 1100, height: 760)

        // Background renders are app-wide, so their queue is one window that
        // opens in the top-trailing corner of the screen, capped at 400×300.
        Window("Render Queue", id: RenderQueueWindowID.value) {
            RenderQueueWindowView()
        }
        .windowResizability(.contentSize)
        .defaultWindowPlacement { _, context in
            let visible = context.defaultDisplay.visibleRect
            let width: CGFloat = 400
            let height: CGFloat = 300
            return WindowPlacement(x: visible.maxX - width, y: visible.minY, width: width, height: height)
        }

        Settings {
            SettingsView()
                .signInSheetPresenter()
                .topUpSheetPresenter()
                .whatsNewSheetPresenter()
        }
        .onChange(of: AppNavigation.shared.settingsHelpRequestCount) { openSettings() }
    }
}
