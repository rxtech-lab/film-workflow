import Foundation
import MotionCore
import MotionSwiftUI
import SkiaKit

/// Both welcome sheets share compiled code, but each visible step owns its playhead and render worker.
enum SetupClipProject {
    /// The opening title has finished typing and the streaming badges are still visible.
    static let posterFrame = 50
    private static var compiledSource: MotionSource?

    private static func source() throws -> MotionSource {
        if let compiledSource { return compiledSource }
        guard let url = Bundle.main.url(forResource: "SetupClips", withExtension: "tsx") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let entry = url.lastPathComponent
        return .files([entry: try String(contentsOf: url, encoding: .utf8), "icons.json": try iconsJSON()], entry: entry)
    }

    static func player(
        for name: String, language: String = Bundle.main.preferredLocalizations.first ?? "en"
    ) async throws -> MotionPlayer {
        // The compositions are already sized for a 2x display. Keep only a couple of frames of the loop.
        let player = MotionPlayer(configuration: .init(scale: 1, backend: .gpu, cacheBytes: 8 << 20, retainsModules: true))
        player.isMuted = true
        player.loops = true
        try player.setProps(String(decoding: try JSONEncoder().encode(words(language: language)), as: UTF8.self))
        await player.load(try source(), compositionID: name)
        if case .failed(let message) = player.status { throw MotionSwiftEngine.Failure(message) }
        // MotionPlayer otherwise falls back to the first composition for an unknown ID.
        guard player.composition?.id == name else { throw MotionSwiftEngine.Failure("Missing setup clip \(name)") }
        compiledSource = player.compiledSource
        return player
    }

    private static func words(language: String) -> [String: String] {
        let bundle = Bundle.main.url(forResource: language, withExtension: "lproj").flatMap(Bundle.init(url:))
            ?? Bundle.main
        let font = switch language {
        case "zh-Hans": "PingFang SC"
        case "zh-Hant-HK": "PingFang HK"
        case "zh-Hant-TW": "PingFang TC"
        case "ja": "Hiragino Sans"
        default: "SF Pro Rounded"
        }
        return [
            "font": font,
            "signIn": String(localized: "Sign In", bundle: bundle),
            "signedIn": String(localized: "You’re signed in", bundle: bundle),
            "next": String(localized: "Next", bundle: bundle),
            "makeVideo": String(localized: "Make My Video", bundle: bundle),
            "agent": String(localized: "Agent", bundle: bundle),
            "model": String(localized: "Model", bundle: bundle),
            "standard": String(localized: "Default", bundle: bundle),
            "play": String(localized: "Play", bundle: bundle),
            "export": String(localized: "Export", bundle: bundle),
            "ask": String(localized: "Ask for a change", bundle: bundle),
            "moon": String(localized: "A trip to the moon", bundle: bundle),
            "birthday": String(localized: "Happy birthday", bundle: bundle),
            "pet": String(localized: "My pet’s big day", bundle: bundle),
            "hello": String(localized: "Hello, world", bundle: bundle),
            "turnOn": String(localized: "Turn On", bundle: bundle),
            "cameraOn": String(localized: "Your camera is on", bundle: bundle),
            "microphoneOn": String(localized: "Your microphone is on", bundle: bundle),
            "showMe": String(localized: "Show Me", bundle: bundle),
        ]
    }
}
