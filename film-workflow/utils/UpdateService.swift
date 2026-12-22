#if os(macOS)
import Sparkle
import AppKit
import FilmCoreProtocol

/// Wraps Sparkle's updater for the macOS app.
///
/// Instantiating the controller with `startingUpdater: true` also starts the
/// scheduled background check, so launching the app is enough to pick up a new
/// release; `checkForUpdates()` backs the explicit menu command.
///
/// The feed lives at the `SUFeedURL` baked into Info.plist
/// (https://update.filmstudio.rxlab.app/appcast.xml) and is verified against the
/// `SUPublicEDKey` there — CI signs each build with the matching private key.
@MainActor
final class UpdateService: NSObject, SPUUpdaterDelegate {
    static let shared = UpdateService()

    private var controller: SPUStandardUpdaterController!
    private var installation: CoreUpdateLease?
    private var installOnQuit = false
    private var deferredInstall: Task<Void, Never>?

    private override init() {
        super.init()
        controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
    }

    func checkForUpdates() {
        guard requestClearance(forTermination: false) else { return }
        controller.checkForUpdates(nil)
    }

    private func requestClearance(forTermination: Bool) -> Bool {
        if installation != nil { return true }
        do {
            let lease = try CoreUpdateLease(installing: true)
            if forTermination { installation = lease }
            return true
        } catch {
            let alert = NSAlert()
            alert.messageText = "An update needs exclusive access to Film Studio"
            alert.informativeText = "Close open films and finish any command-line sessions before updating."
            alert.runModal()
            return false
        }
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        installOnQuit = true
        return false
    }

    // Sparkle can skip the postponement callback when an installation
    // resumes or the application won't relaunch. Gate termination as well.
    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        installOnQuit = true
    }

    func canTerminateForUpdate() -> Bool {
        !installOnQuit || requestClearance(forTermination: true)
    }

    /// Applies to both scheduled and manual updates. A running helper may be
    /// using resources from this bundle even when the app has no film open.
    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        do { _ = try CoreUpdateLease(installing: true) }
        catch {
            throw NSError(domain: "RxFilmStudio.Updater", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Close open films and wait for filmstudio-core jobs to finish before updating."
            ])
        }
    }

    /// A client may have started while Sparkle downloaded the update.
    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        installOnQuit = true
        guard installation == nil else { return false }
        installation = try? CoreUpdateLease(installing: true)
        guard installation == nil else { return false }
        let alert = NSAlert()
        alert.messageText = "Film Studio is waiting to update"
        alert.informativeText = "Close your films and finish any command-line sessions. The update will continue automatically."
        alert.runModal()
        deferredInstall?.cancel()
        deferredInstall = Task {
            while !Task.isCancelled {
                if let lease = try? CoreUpdateLease(installing: true) {
                    installation = lease
                    installHandler()
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        deferredInstall?.cancel()
        installation = nil
        installOnQuit = false
    }
}
#endif
