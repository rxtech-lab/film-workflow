import CryptoKit
import FilmCoreProtocol
import Foundation
import Testing
@testable import FilmCore

@MainActor
struct CoreUpdaterTests {
    @Test func automaticUpdatesRequireOptInAndWaitADayBetweenStarts() throws {
        let name = "CoreUpdaterTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var starts = 0
        func schedule(_ time: TimeInterval) {
            CoreUpdater.scheduleIfDue(defaults: defaults, now: time) { starts += 1 }
        }
        schedule(100_000)
        #expect(starts == 0)
        defaults.set(true, forKey: "automaticCLIUpdates")
        schedule(100_000)
        schedule(186_399)
        #expect(starts == 1)
        schedule(186_400)
        #expect(starts == 2)
        defaults.set(false, forKey: "automaticCLIUpdates")
        schedule(300_000)
        #expect(starts == 2)
    }

    @Test func releaseOrderingIsNumericAndStrict() throws {
        let release = CoreUpdater.Release(version: "1.10.0", signature: Data())
        #expect(try release.isNewer(than: "1.9.99"))
        #expect(try !release.isNewer(than: "1.10.0"))
        #expect(try !release.isNewer(than: "2.0.0"))
        for version in ["1..2", "1.0", "01.0.0", "1.-1.0", "1.2.3-rc1", "1.0.1/other"] {
            #expect(throws: RPCError.self) { _ = try release.isNewer(than: version) }
        }
    }

    @Test func commandModesDoNotAcceptUnrelatedOptions() throws {
        guard case .update(.check) = try CommandOptions(["check-update"]).mode,
              case .update(.automatic(false)) = try CommandOptions(["update", "--auto", "off"]).mode,
              case .desktop(7711) = try CommandOptions(["mcp", "--desktop"]).mode else {
            Issue.record("Wrong CLI mode")
            return
        }
        for args in [["update", "--auto", "maybe"], ["mcp", "--desktop", "--port", "0"],
                     ["mcp", "--desktop", "--film", "movie"], ["mcp", "--desktop", "--port", "65536"]] {
            #expect(throws: RPCError.self) { _ = try CommandOptions(args) }
        }
    }

    @Test func signedUpgradeAndActiveWriter() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let installed = root.appending(path: "installed.app")
        let candidate = root.appending(path: "FilmStudioCore.app")
        let archive = root.appending(path: "update.zip")
        func run(_ tool: String, _ args: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = args
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        for (app, version) in [(installed, "1.0.0"), (candidate, "1.1.0")] {
            let mac = app.appending(path: "Contents/MacOS")
            try fm.createDirectory(at: mac, withIntermediateDirectories: true)
            let binary = mac.appending(path: "filmstudio-core")
            try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binary)
            let info = ["CFBundleExecutable": "filmstudio-core", "CFBundleIdentifier": CoreUpdater.identifier,
                        "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version]
            try PropertyListEncoder().encode(info).write(to: app.appending(path: "Contents/Info.plist"))
            try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        }
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", candidate.path, archive.path])
        let signingKey = Curve25519.Signing.PrivateKey()
        let signature = try signingKey.signature(for: Data(contentsOf: archive))
        let release = CoreUpdater.Release(version: "1.1.0", signature: signature)
        try release.verify(archive, publicKey: signingKey.publicKey.rawRepresentation)
        let otherKey = Curve25519.Signing.PrivateKey()
        #expect(throws: RPCError.self) { try release.verify(archive, publicKey: otherKey.publicKey.rawRepresentation) }
        func install() throws {
            try CoreUpdater.replace(archive, in: installed, current: "1.0.0", release: release)
        }
        let info = installed.appending(path: "Contents/Info.plist")
        func version() throws -> String? {
            try PropertyListDecoder().decode([String: String].self, from: Data(contentsOf: info))["CFBundleShortVersionString"]
        }
        try withExtendedLifetime(CoreUpdateLease(installing: false)) { () throws -> Void in
            #expect(throws: RPCError.self) { try install() }
            #expect(try version() == "1.0.0")
        }
        try install()
        #expect(try version() == "1.1.0")
        #expect(throws: RPCError.self) { try install() }
    }
}
