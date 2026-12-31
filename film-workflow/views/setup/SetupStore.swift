import Foundation
import Observation

/// One screen of the first-launch setup. The raw value names the screen's clip.
enum SetupStep: String, CaseIterable, Identifiable {
    case hello, account, agent, buttons, video

    var id: String { rawValue }
    var next: SetupStep? { neighbour(1) }
    var previous: SetupStep? { neighbour(-1) }

    private func neighbour(_ offset: Int) -> SetupStep? {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self), all.indices.contains(index + offset) else { return nil }
        return all[index + offset]
    }
}

/// Whether the welcome window shows setup or the project picker.
@MainActor
@Observable
final class SetupStore {
    static let completedKey = "setup.completed"

    static let shared: SetupStore = {
        let process = ProcessInfo.processInfo
        let isUITesting = process.arguments.contains("-uiTesting")
        let isTesting = isUITesting || NSClassFromString("XCTestCase") != nil
        let defaults = isUITesting
            ? process.environment["FLOWCYCUT_SETUP_TEST_SUITE"].flatMap(UserDefaults.init(suiteName:)) ?? .standard
            : .standard
        return SetupStore(
            defaults: defaults,
            // Someone who has seen What's New or opened a film before this
            // screen existed is not a new user.
            isExistingUser: !isTesting && (!WhatsNewStore.shared.seenIDs.isEmpty
                || !ProjectDocumentController.shared.recentDocumentURLs.isEmpty),
            automaticallyPresents: !isTesting || process.arguments.contains("-showSetupForTesting"),
            didFinishFirstRun: { WhatsNewStore.shared.markSeen(WhatsNewFeature.all) }
        )
    }()

    private(set) var isActive: Bool
    var step: SetupStep = .hello

    private let defaults: UserDefaults
    private var isFirstRun: Bool
    /// Nothing is "new" to someone who has just met the app, so the announcement
    /// cards should not follow setup.
    private let didFinishFirstRun: () -> Void

    init(defaults: UserDefaults, isExistingUser: Bool, automaticallyPresents: Bool,
         didFinishFirstRun: @escaping () -> Void = {}) {
        self.defaults = defaults
        self.didFinishFirstRun = didFinishFirstRun
        let needsSetup = automaticallyPresents && !isExistingUser && !defaults.bool(forKey: Self.completedKey)
        isActive = needsSetup
        isFirstRun = needsSetup
    }

    /// Shows setup again from the File menu.
    func restart() {
        guard !isActive else { return }
        step = .hello
        isActive = true
    }

    func finish() {
        defaults.set(true, forKey: Self.completedKey)
        if isFirstRun { didFinishFirstRun() }
        isFirstRun = false
        isActive = false
    }
}
