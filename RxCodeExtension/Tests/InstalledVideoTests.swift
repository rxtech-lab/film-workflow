import AVFoundation
import CryptoKit
import Foundation
import RxCodeCore
import RxCodeExtensionBuild
import RxCodeExtensionDistribution
import RxCodeExtensionSDK
import Testing

private struct OfflineCatalog: ExtensionCatalog {
    func releases() async throws -> [CatalogExtensionRelease] { throw URLError(.notConnectedToInternet) }
    func download(_ release: CatalogExtensionRelease, to file: URL) async throws { throw URLError(.notConnectedToInternet) }
    func revocations() async throws -> (Data, HTTPURLResponse) { throw URLError(.notConnectedToInternet) }
}

private struct PackageFixture {
    let dir: URL
    let support: URL
    let release: ExtensionReleaseEnvelope
    let keys: [String: Data]
    let developerIDs: Set<String>
    let policyKey = Curve25519.Signing.PrivateKey()
    var archive: URL { dir.appending(path: "FlowcyCut.zip") }

    init() throws {
        let env = ProcessInfo.processInfo.environment
        dir = URL(filePath: try #require(env["FLOWCYCUT_PACKAGE"]))
        support = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        release = try JSONDecoder().decode(ExtensionReleaseEnvelope.self, from: Data(contentsOf: dir.appending(path: "signature.json")))
        try #require(release.id == ExtensionManifest.flowcyCutID && release.pluginApi == "2.1")
        if env["FLOWCYCUT_PRODUCTION"] == "1" {
            let pins = try #require(ExtensionProductionTrust.bundled)
            try #require(pins.flowcyCut == release.keyId && pins.appleSigning == .developerID)
            keys = pins.keys
        } else {
            keys = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: dir.appending(path: "keys.json")))
        }
        developerIDs = env["FLOWCYCUT_PRODUCTION"] == "1" || env["FLOWCYCUT_DEVELOPER_ID"] == "1" ? Set(keys.keys) : []
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: false)
    }

    func installer(activate: @escaping @Sendable (InstalledRelease) async throws -> Void = { _ in },
                   blocked: @escaping @Sendable (String) async -> Void = { _ in }) throws -> ExtensionCatalogService {
        let policy = try ExtensionRevocationStore(file: support.appending(path: "policy"), publicKey: policyKey.publicKey.rawRepresentation)
        return ExtensionCatalogService(support: support, keys: keys, revocations: policy, catalog: OfflineCatalog(),
            developerIDSignedKeys: developerIDs, activate: activate, deactivate: { _ in }, blocked: blocked)
    }
}

@Suite struct InstalledVideoTests {
    @Test func signedInstallRecovery() async throws {
        let fixture = try PackageFixture()
        defer { try? FileManager.default.removeItem(at: fixture.support) }
        let release = fixture.release
        let id = release.id
        let first = try fixture.installer(activate: { _ in throw URLError(.cannotConnectToHost) })
        var invalid = release
        invalid.signature = Data(repeating: 0, count: 64).base64EncodedString()
        await #expect(throws: ExtensionVerificationError.badSignature) {
            try await first.install(fixture.archive, envelope: invalid, source: .flowcy, explicit: true)
        }
        let damaged = fixture.support.appending(path: "damaged.zip")
        try FileManager.default.copyItem(at: fixture.archive, to: damaged)
        let file = try FileHandle(forWritingTo: damaged)
        try file.truncate(atOffset: 512)
        try file.close()
        await #expect(throws: ExtensionVerificationError.digestMismatch) {
            try await first.install(damaged, envelope: release, source: .flowcy, explicit: true)
        }
        await #expect(throws: URLError(.cannotConnectToHost)) {
            try await first.install(fixture.archive, envelope: release, source: .flowcy, explicit: true)
        }
        #expect(try await first.installed().isEmpty)

        let retry = try fixture.installer()
        try await retry.install(fixture.archive, envelope: release, source: .flowcy, explicit: true)
        try await retry.setEnabled(false, id: id)
        actor Blocks {
            var ids: [String] = []
            func record(_ id: String) { ids.append(id) }
        }
        let blocks = Blocks()
        let reopened = try fixture.installer(blocked: { await blocks.record($0) })
        await #expect(throws: ExtensionCatalogService.InstallError.disabled) {
            try await reopened.verifiedForActivation(id: id)
        }
        try await reopened.setEnabled(true, id: id)
        let installed = try await reopened.verifiedForActivation(id: id)
        #expect(installed.envelope == release)

        let plan = PlanVideoLedger.Approval(plan: UUID(), revision: UUID(), settings: .init(), account: "fixture",
                                            session: UUID(), source: "Existing plan", instructions: "")
        let job = try PlanVideoLedger(root: fixture.support.appending(path: "PlanVideos"), approval: plan)
        let sample = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixture/Review/PlanVideo.mp4")
        let attachment = job.folder.appending(path: "video.mp4")
        try FileManager.default.copyItem(at: sample, to: attachment)

        // Only the synthetic revocation policy uses this ephemeral key.
        let policy = try JSONSerialization.data(withJSONObject: [
            "format": ExtensionRevocations.supportedFormat, "sequence": 1, "issuedAt": "2026-12-31T00:00:00Z",
            "revokedKeyIds": [String](), "revokedReleases": [["id": id, "version": release.version, "sha256": release.sha256]]
        ])
        try await reopened.seedBaseline(data: policy, signature: ExtensionRevocations.sign(rawPayload: policy, key: fixture.policyKey))
        #expect(await blocks.ids == [id])
        let restarted = try fixture.installer()
        await #expect(throws: ExtensionVerificationError.revoked) {
            try await restarted.verifiedForActivation(id: id)
        }
        await #expect(throws: ExtensionVerificationError.revoked) {
            try await restarted.install(fixture.archive, envelope: release, source: .flowcy, explicit: true)
        }
        try await restarted.uninstall(id: id)
        #expect(try Data(contentsOf: attachment) == Data(contentsOf: sample))
        #expect(try await AVURLAsset(url: attachment).load(.isPlayable))
    }

    @Test func installedVideo() async throws {
        let fixturePackage = try PackageFixture()
        let (support, dir, release) = (fixturePackage.support, fixturePackage.dir, fixturePackage.release)
        defer { try? FileManager.default.removeItem(at: support) }
        let installer = try fixturePackage.installer()
        try await installer.install(fixturePackage.archive, envelope: release, source: .flowcy, explicit: true)
        let installed = try await installer.verifiedForActivation(id: ExtensionManifest.flowcyCutID)
        try #require(installed.manifest.contributes.planSections?.first?.id == "plan-video")
        let media = installed.container.appending(path: "Contents/Extensions/Service.appex/Contents/Resources")
        let renderer = media.appending(path: "Renderer/motionswift")
        let template = try String(contentsOf: media.appending(path: "PlanVideoTemplates/index.tsx"), encoding: .utf8)
        let selection = PlanAgentSelection(agentID: "fixture", providerID: "offline", modelID: "director", runtimeID: "isolated", thinking: "high")
        let interaction = UUID()
        let plan = UUID()
        let host = RxCodeHost { request in
            let response: PlanReply
            switch try request.decode(PlanRequest.self) {
            case .showPicker(plan): response = .pending(interaction)
            case .selection(interaction): response = .selected(selection)
            default: throw ExtensionCallError.permissionDenied
            }
            return try ExtensionResponse(replyingTo: request, value: response)
        }
        func invoke(_ action: String, _ id: UUID, host: RxCodeHost, scene: Int? = nil) async throws -> PlanReply {
            var arguments = ["id": id.uuidString]
            if let scene { arguments["scene"] = String(scene) }
            let reply = try await PlanVideoProvider.handle("planVideo." + action, arguments, host)
            return try JSONDecoder().decode(PlanReply.self, from: Data(reply.utf8))
        }
        await #expect(throws: ExtensionCallError.self) { try await invoke("pick", UUID(), host: host) }
        guard case .pending(let token) = try await invoke("pick", plan, host: host),
              case .selected(let agent) = try await invoke("selected", token, host: host), agent == selection else {
            Issue.record("Selection did not round-trip")
            return
        }
        var settings = PlanVideoSettings()
        settings.selection = agent
        let approval = PlanVideoLedger.Approval(plan: plan, revision: UUID(), settings: settings, account: "offline",
                                               session: UUID(), source: "Explain account sharing", instructions: "")
        let authorized = RxCodeHost { request in
            let operation = try request.decode(PlanRequest.self)
            switch operation {
            case .start(approval.id), .speech(approval.id, 0...1):
                return try ExtensionResponse(replyingTo: request, value: PlanReply.pending(approval.id))
            default: throw ExtensionCallError.permissionDenied
            }
        }
        await #expect(throws: ExtensionCallError.self) { try await invoke("start", UUID(), host: authorized) }
        await #expect(throws: ExtensionCallError.self) { try await invoke("speech", approval.id, host: authorized, scene: 2) }
        guard case .pending(approval.id) = try await invoke("start", approval.id, host: authorized) else {
            Issue.record("Failed to start approved job")
            return
        }
        let job = try PlanVideoLedger(root: support, approval: approval)
        let fixture = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Fixture/scenes.json")
        let output = try await job.perform(index: 0, speech: false, input: Data(approval.source.utf8), authorize: {}) { _ in
            try await Task.sleep(for: .seconds(13))
            return try Data(contentsOf: fixture)
        }
        let document = try PlanVideoDocument.checked(output)
        let restored = try PlanVideoLedger(root: support, approval: approval)
        let project = restored.folder.appending(path: "render")
        try FileManager.default.createDirectory(at: project.appending(path: "public"), withIntermediateDirectories: true)
        func run(_ action: String, to url: URL, extra: [String] = []) throws {
            func resolve(_ url: URL) throws -> String {
                guard let path = realpath(url.path, nil) else { throw CocoaError(.fileNoSuchFile) }
                defer { free(path) }
                return String(cString: path)
            }
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/sandbox-exec")
            let bin = renderer.deletingLastPathComponent()
            process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "TMPDIR": project.path, "RXCODE_RENDER_DIRECTORY": project.path]
            process.currentDirectoryURL = project
            process.arguments = ["-D", "BIN=" + (try resolve(bin)), "-D", "JOB=" + (try resolve(project)), "-p",
                                 ExtensionRenderOutput.sandboxProfile, renderer.path, action, "--project", project.path,
                                 "--entry", "index.tsx", "--compiler=portable", "PlanVideo", url.path] + extra
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0)
        }
        try document.composition(template: template, frames: Array(repeating: 90, count: document.scenes.count), style: settings.style)
            .write(to: project.appending(path: "index.tsx"))
        for i in document.scenes.indices {
            try run("still", to: project.appending(path: "preview-\(i).png"), extra: ["--frame=\(90 * i + 65)"])
        }
        var frames = [Int]()
        for (i, scene) in document.scenes.enumerated() {
            let url = project.appending(path: "public/scene-\(i).mp3")
            guard case .pending(approval.id) = try await invoke("speech", approval.id, host: authorized, scene: i) else {
                Issue.record("Failed to redeem approved speech")
                return
            }
            let speech = try await restored.perform(index: i, speech: true, input: Data(scene.narration.utf8), authorize: {}) { _ in
                if i == 0 { try await Task.sleep(for: .seconds(13)) }
                return try Data(contentsOf: dir.appending(path: "fixture-\(i).mp3"))
            }
            try speech.write(to: url)
            frames.append(Int(ceil(try await AVURLAsset(url: url).load(.duration).seconds * 30)) + 10)
        }
        try document.composition(template: template, frames: frames, style: settings.style)
            .write(to: project.appending(path: "index.tsx"))
        let temp = project.appending(path: "result.mp4")
        try run("render", to: temp)
        let asset = AVURLAsset(url: temp)
        try #require(try await asset.load(.isPlayable))
        let picture = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await picture.load(.naturalSize)
        let fps = try await picture.load(.nominalFrameRate)
        let duration = try await asset.load(.duration).seconds
        #expect(size == CGSize(width: 1920, height: 1080))
        #expect(abs(fps - 30) < 0.01)
        #expect(abs(duration - Double(frames.reduce(0,+)) / 30) < 0.1)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        #expect(!tracks.isEmpty)
        let attachment = job.folder.appending(path: "video.mp4")
        try FileManager.default.moveItem(at: temp, to: attachment)
        try await installer.uninstall(id: release.id)
        #expect(FileManager.default.fileExists(atPath: attachment.path))
        #expect(restored.approval.plan == plan)
        #expect(restored.approval.section == "plan-video")
    }
}
