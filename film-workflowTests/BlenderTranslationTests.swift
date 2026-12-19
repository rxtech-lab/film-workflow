import Foundation
import SwiftData
import Testing
@testable import film_workflow

@Suite("3D film text and translations", .serialized)
@MainActor
struct BlenderTranslationTests {
    private let scene = BlenderScene(name: "Scene", first: 1, last: 3, step: 1,
                                     fpsNumerator: 24, fpsDenominator: 1, width: 160, height: 90)
    private static let blender = "/Applications/Blender.app/Contents/MacOS/Blender"

    private func temporaryURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appending(path: "\(name)-\(UUID())")
    }

    private func design() -> BlenderDesign {
        var design = BlenderDesign.starter(scene: scene)
        design.nodes.append(.new(name: "Headline", kind: .text))
        return design
    }

    private func call(_ name: String, _ arguments: [String: Any], in document: ProjectDocument) async throws -> [String: Any] {
        let result = try await MCPToolRegistry.invoke(name: name, arguments: arguments, container: document.container)
        return try #require(result["structuredContent"] as? [String: Any])
    }

    @Test("Text objects stand upright, need visible text and only text objects carry it")
    func textValidation() throws {
        let node = BlenderNode.new(name: "Headline", kind: .text)
        #expect(node.text == BlenderNode.defaultText)
        #expect(node.pose.rotation.x == 90)
        var valid = design()
        try valid.validate()
        valid.nodes[3].text = "Line one\n二行目"
        try valid.validate()
        for text in ["", "   ", "Tab\there", String(repeating: "a", count: BlenderNode.maximumTextLength + 1)] {
            var invalid = design()
            invalid.nodes[3].text = text
            #expect(throws: BlenderFailure.self) { try invalid.validate() }
        }
        var missing = design()
        missing.nodes[3].text = nil
        #expect(throws: BlenderFailure.self) { try missing.validate() }
        var cube = design()
        cube.nodes[0].text = "Cube"
        #expect(throws: BlenderFailure.self) { try cube.validate() }
    }

    @Test("A language keeps its render until its text, scene or source changes")
    func translationState() throws {
        let fingerprintFile = temporaryURL("Fingerprint")
        try Data("blend".utf8).write(to: fingerprintFile)
        defer { try? FileManager.default.removeItem(at: fingerprintFile) }
        let fingerprint = try #require(BlenderFingerprint(fingerprintFile))
        var link = BlenderLink()
        link.scenes = [scene]
        link.selected = scene.name
        link.inspected = fingerprint
        let id = UUID().uuidString
        link.setTranslation("ja", texts: [id: "タイトル"], engine: "Claude", model: "opus")
        #expect(link.languages == ["ja"])
        let translation = try #require(link.translation("ja"))
        #expect(link.needsRender(translation))

        let timing = BlenderTiming(scene: scene.name, first: 1, last: 3, step: 1, fpsNumerator: 24,
                                   fpsDenominator: 1, frameCount: 3)
        let movie = BlenderMovie(relativePath: "Media/Blender/x/Renders/y.mov", fingerprint: fingerprint,
                                 timing: timing, scene: scene, transparent: false, byteCount: 1)
        link.updateTranslation("ja") {
            $0.movie = movie
            $0.renderedTexts = $0.texts
            $0.failure = "old failure"
        }
        #expect(!link.needsRender(try #require(link.translation("ja"))))
        link.setTranslation("ja", texts: [id: "タイトル"])
        #expect(link.translation("ja")?.failure == "old failure")
        link.setTranslation("ja", texts: [id: "見出し"])
        #expect(link.translation("ja")?.failure == nil)
        #expect(link.needsRender(try #require(link.translation("ja"))))

        // Language state never makes an original render look stale.
        var other = link
        other.activeLanguage = "ja"
        other.removeTranslation("ja")
        #expect(other.withoutLanguages == link.withoutLanguages)
        #expect(other.translations?.isEmpty == true)
        #expect(link.adoptingLanguages(of: other).translations?.isEmpty == true)
    }

    @Test("Agents save, activate and remove a language by text-object id")
    func agentTranslation() async throws {
        let url = temporaryURL("BlenderTranslation").appendingPathExtension("rxfilmstudio")
        defer { try? FileManager.default.removeItem(at: url) }
        let document = try ProjectDocument.create(at: url)
        let context = document.container.mainContext
        let asset = ImportedAsset(name: "Title", kind: .video, originalPath: "")
        let output = url.appending(path: "Fixture.blend")
        try Data("fixture".utf8).write(to: output)
        let design = design()
        try BlenderAuthoring.publish(output, design: design, to: asset, context: context)
        let textID = design.nodes[3].id.uuidString
        let footage = asset.id.uuidString

        let read = try await call("blender_get_scene", ["footage_id": footage], in: document)
        let nodes = try #require(read["nodes"] as? [[String: Any]])
        #expect(nodes.contains { $0["kind"] as? String == "text" && $0["text"] as? String == BlenderNode.defaultText })

        let cameraID = design.nodes[1].id.uuidString
        for texts in [[["id": cameraID, "text": "Camera"]], [["id": textID, "text": ""]], [[String: String]]()] {
            await #expect(throws: (any Error).self) {
                _ = try await call("blender_set_translation", ["footage_id": footage, "language": "ja", "texts": texts], in: document)
            }
        }
        let saved = try await call("blender_set_translation", [
            "footage_id": footage, "language": "ja", "texts": [["id": textID.lowercased(), "text": "タイトル"]]
        ], in: document)
        let languages = try #require(saved["translations"] as? [[String: Any]])
        #expect(languages.first?["language"] as? String == "ja")
        #expect(languages.first?["status"] as? String == "needs_render")
        #expect(asset.blenderLink?.translation("ja")?.texts == [textID: "タイトル"])
        #expect(asset.blenderLink?.activeLanguage == "ja")

        var index = LibraryIndex()
        index.imported = [asset]
        let row = try #require(index.rows().first)
        #expect(row.supportsTranslation)
        #expect(row.supportedLanguages == ["ja"])
        #expect(row.activeLanguage == "ja")
        #expect(ProjectTranslationTarget(libraryItem: row.id) == .blender(asset.id))
        // Without a render the original stays in use, so cuts never point at a missing movie.
        #expect(asset.blenderURL(language: "ja") == nil)

        _ = try await call("blender_set_translation", ["footage_id": footage, "language": "ja", "remove": true], in: document)
        #expect(asset.blenderLink?.translations?.isEmpty == true)
        #expect(asset.blenderLink?.activeLanguage == nil)
        await document.close()
    }

    @Test("Scripts the built-in font lacks use a covering system font")
    func fonts() throws {
        #expect(BlenderTextFont.path(for: "Hello, Привет") == nil)
        for (text, language) in [("タイトル", "ja"), ("标题", "zh-Hans"), ("제목", "ko")] {
            let path = try #require(BlenderTextFont.path(for: text, language: language))
            #expect(FileManager.default.isReadableFile(atPath: path))
        }
        #expect(BlenderTextFont.paths(for: ["a": "Title", "b": "タイトル"], language: "ja").keys.sorted() == ["b"])
    }

    @Test("A real text object round-trips and each language renders its own text",
          .enabled(if: FileManager.default.isExecutableFile(atPath: blender), "Requires a local Blender installation"))
    func realRender() async throws {
        let installation = try BlenderProvider.validate(URL(filePath: "/Applications/Blender.app"))
        let folder = temporaryURL("BlenderText")
        defer { try? FileManager.default.removeItem(at: folder) }
        var design = design()
        design.nodes[3].text = "Hello"
        design.nodes[3].pose.location = .init(x: 0, y: 0, z: 1)
        let source = try await BlenderDesignService.write(design, replacing: nil, installation: installation,
                                                          source: nil, directory: folder.appending(path: "create"))
        let read = try await BlenderDesignService.read(installation: installation, source: source,
                                                       directory: folder.appending(path: "read"), scene: nil)
        let text = try #require(read.nodes.first { $0.kind == .text })
        #expect(text.id == design.nodes[3].id)
        #expect(text.text == "Hello")
        #expect(text.pose.rotation.x.rounded() == 90)

        var edited = read
        edited.nodes[edited.nodes.firstIndex { $0.kind == .text }!].text = "こんにちは"
        let copy = try await BlenderDesignService.write(edited, replacing: read, installation: installation,
                                                        source: source, directory: folder.appending(path: "save"))
        let reread = try await BlenderDesignService.read(installation: installation, source: copy,
                                                         directory: folder.appending(path: "reread"), scene: nil)
        #expect(reread.nodes.first { $0.kind == .text }?.text == "こんにちは")

        let original = try await BlenderProvider.render(installation: installation, source: source,
                                                        directory: folder.appending(path: "original"),
                                                        scene: scene, transparent: false) { _ in }
        let texts = [text.id.uuidString: "タイトル"]
        let translated = try await BlenderProvider.render(
            installation: installation, source: source, directory: folder.appending(path: "ja"), scene: scene,
            transparent: false, texts: texts, fonts: BlenderTextFont.paths(for: texts, language: "ja")) { _ in }
        #expect(translated.frameCount == original.frameCount)
        #expect(try Data(contentsOf: translated.thumbnailURL) != Data(contentsOf: original.thumbnailURL))
        // The source is never modified by a language render.
        let after = try await BlenderDesignService.read(installation: installation, source: source,
                                                        directory: folder.appending(path: "after"), scene: nil)
        #expect(after.nodes.first { $0.kind == .text }?.text == "Hello")
    }
}
