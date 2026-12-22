import CryptoKit
import Darwin
import FilmCoreProtocol
import Foundation

@MainActor
enum CoreUpdater {
    enum Action {
        case check, install, automatic(Bool)

        init?(_ arguments: [String]) {
            switch arguments {
            case ["check-update"], ["update", "--check"]: self = .check
            case ["update"]: self = .install
            case ["update", "--auto", "on"]: self = .automatic(true)
            case ["update", "--auto", "off"]: self = .automatic(false)
            default: return nil
            }
        }
    }

    struct Release: Decodable {
        let version: String
        let signature: Data

        func isNewer(than installed: String) throws -> Bool {
            func components(_ text: String) throws -> [Int] {
                let values = text.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
                guard values.count == 3, values.allSatisfy({ $0 >= 0 }),
                      values.map(String.init).joined(separator: ".") == text else {
                    throw RPCError(-32006, "Invalid release version")
                }
                return values
            }
            return try components(installed).lexicographicallyPrecedes(components(version))
        }

        func verify(_ archive: URL, publicKey: Data) throws {
            let key = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
            let data = try Data(contentsOf: archive, options: .mappedIfSafe)
            guard key.isValidSignature(signature, for: data) else {
                throw RPCError(-32006, "Invalid CLI archive signature")
            }
        }
    }

    static let identifier = "rxlab.film-workflow.core"
    static var standalone: Bool { Bundle.main.bundleIdentifier == identifier }
    private static let releases = URL(string: "https://github.com/rxtech-lab/film-workflow/releases/")!
    private static let automatic = "automaticCLIUpdates"
    private static let lastCheck = "lastCLIUpdateCheck"

    static func scheduleIfDue(executable: URL) {
        guard standalone else { return }
        scheduleIfDue(defaults: .standard, now: Date().timeIntervalSince1970) {
            try startWorker(executable: executable)
        }
    }

    static func scheduleIfDue(defaults: UserDefaults, now: TimeInterval, start: () throws -> Void) {
        guard defaults.bool(forKey: automatic), now - defaults.double(forKey: lastCheck) >= 86400 else { return }
        do {
            try start()
            defaults.set(now, forKey: lastCheck)
        } catch {
            FileHandle.standardError.write(Data("Could not start automatic CLI update\n".utf8))
        }
    }

    private static func startWorker(executable: URL) throws {
        // This process has already disconnected. Let a fresh invocation update
        // without holding open any of the calling script's pipes or credentials.
        let worker = Process()
        worker.executableURL = executable
        worker.arguments = ["update"]
        worker.environment = [:]
        worker.currentDirectoryURL = URL(fileURLWithPath: "/")
        worker.standardInput = FileHandle.nullDevice
        worker.standardOutput = FileHandle.nullDevice
        worker.standardError = FileHandle.nullDevice
        try worker.run()
    }

    static func run(_ action: Action) async throws -> JSONValue {
        let installed = FilmProtocol.coreVersion
        let defaults = UserDefaults.standard
        var result: [String: JSONValue] = ["coreVersion": .string(installed),
            "managedBy": .string(standalone ? "filmstudio-core" : "RxFilmStudio")]
        if case .automatic(let enabled) = action {
            guard standalone else { throw managed }
            defaults.set(enabled, forKey: automatic)
            defaults.removeObject(forKey: lastCheck)
            result["automatic"] = .bool(enabled)
            return .object(result)
        }
        if case .install = action, !standalone { throw managed }
        if standalone { result["automatic"] = .bool(defaults.bool(forKey: automatic)) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(from: releases.appending(path: "latest/download/filmstudio-core.json"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw RPCError(-32006, "CLI release metadata is unavailable")
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        let newer = try release.isNewer(than: installed)
        result["latestVersion"] = .string(release.version)
        result["updateAvailable"] = .bool(newer)
        if case .install = action, newer {
            let url = releases.appending(path: "download/v\(release.version)/filmstudio-core-macos-arm64.zip")
            let (archive, response) = try await session.download(from: url)
            defer { try? FileManager.default.removeItem(at: archive) }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let key = Bundle.main.infoDictionary?["SUPublicEDKey"] as? String,
                  let bytes = Data(base64Encoded: key) else { throw RPCError(-32006, "Missing CLI archive or update key") }
            try release.verify(archive, publicKey: bytes)
            try replace(archive, in: Bundle.main.bundleURL, current: installed, release: release)
            result["coreVersion"] = .string(release.version)
            result["updateAvailable"] = .bool(false)
            result["updated"] = .bool(true)
        }
        return .object(result)
    }

    private static let managed = RPCError(-32006, "Update the embedded CLI using RxFilmStudio > Check for Updates")

    /// Only signed archives reach ditto. Stage on the installation volume, then
    /// swap directories atomically so launchers never point at a partial install.
    static func replace(_ archive: URL, in app: URL, current: String, release: Release) throws {
        let manager = FileManager.default
        let stage = app.deletingLastPathComponent().appending(path: ".filmstudio-\(UUID().uuidString)")
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: stage) }
        let candidate = stage.appending(path: "FilmStudioCore.app")
        func run(_ path: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw RPCError(-32006, "CLI package validation failed") }
        }
        try run("/usr/bin/ditto", ["-x", "-k", archive.path, stage.path])
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", candidate.path])
        let lease = try CoreUpdateLease(installing: true)
        defer { withExtendedLifetime(lease) {} }
        func validate(_ root: URL, version: String) throws {
            let data = try Data(contentsOf: root.appending(path: "Contents/Info.plist"))
            let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            guard info?["CFBundleIdentifier"] as? String == identifier,
                  info?["CFBundleShortVersionString"] as? String == version,
                  info?["CFBundleExecutable"] as? String == "filmstudio-core",
                  manager.isExecutableFile(atPath: root.appending(path: "Contents/MacOS/filmstudio-core").path)
            else { throw RPCError(-32006, "CLI installation or version mismatch") }
        }
        try validate(app, version: current)
        try validate(candidate, version: release.version)
        guard try release.isNewer(than: current),
              renamex_np(app.path, candidate.path, UInt32(RENAME_SWAP)) == 0 else {
            throw RPCError(-32006, "Unable to swap CLI bundles")
        }
    }
}
