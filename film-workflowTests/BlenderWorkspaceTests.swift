import Foundation
import SwiftData
import Testing
import VideoEditorCore

@testable import film_workflow

@Suite("Linked Blender footage")
@MainActor
struct BlenderWorkspaceTests {
    private let scene = BlenderScene(name: "Studio", first: 1, last: 240, step: 1,
                                     fpsNumerator: 24, fpsDenominator: 1, width: 640, height: 360)

    private func source(at root: URL, folder: String) throws -> URL {
        let directory = root.appending(path: folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appending(path: "Studio.BLEND")
        try Data(folder.utf8).write(to: source)
        return source
    }

    /// Publication takes an already validated result. Stand-in bytes here let
    /// failure and recovery tests run independently of Blender or a codec.
    private func result(_ storage: ProjectStorage) throws -> BlenderRenderResult {
        let directory = try storage.blenderJob(UUID())
        let movie = directory.appending(path: "render.mov")
        let thumbnail = directory.appending(path: "thumbnail.jpg")
        try Data([1, 2]).write(to: movie)
        try Data([3]).write(to: thumbnail)
        return BlenderRenderResult(scene: scene, frameCount: scene.frameCount, movieURL: movie, thumbnailURL: thumbnail)
    }

    @Test("Existing Blender links keep their source paths and show the 3D film badge")
    func legacyFilmLink() throws {
        let asset = ImportedAsset(name: "Orbit", kind: .video, originalPath: "")
        let revision = UUID()
        // Use the saved format directly so a change to the encoder cannot also change the fixture.
        asset.externalSourceData = Data("""
            {"editor":"blender","managedSource":{"owner":"\(asset.id)","revision":"\(revision)"},
             "scenes":[],"transparent":false,"incompatible":false}
            """.utf8)
        let link = try #require(asset.blenderLink)
        #expect(link.editor == "blender")
        #expect(link.managedSource?.relativePath == "Media/Blender/\(asset.id)/Sources/\(revision).blend")

        let workspace = BlenderWorkspace()
        workspace.assets = [asset.id: asset]
        #expect(workspace.badges["imported:\(asset.id)"] == String(localized: "3D"))
    }

    @Test("Mixed imports only apply the storage choice to ordinary footage", arguments: [true, false])
    func mixedImport(copy: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let blend = try source(at: root, folder: "Source")
        let image = root.appending(path: "Poster.png")
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")?.write(to: image)
        let doc = try ProjectDocument.create(at: root.appending(path: "Mixed.rxfilmstudio"))
        let group = UUID()
        for url in [image, blend] {
            let kind = try #require(MediaImportSheet.kind(of: url))
            let asset = try await MediaImporter.prepare(url: url, kind: kind, name: url.lastPathComponent,
                                                        groupID: group, storage: doc.storage, copy: copy, securityScoped: true)
            #expect(asset.groupID == group)
            #expect(asset.modelContext == nil)
            if url == blend {
                #expect(asset.isReferenced && asset.relativePath == nil && !asset.canDrag)
                #expect(asset.blenderSourceURL()?.path == blend.path)
                #expect(asset.resolveURL() == nil)
            } else {
                #expect(asset.kindEnum == .image && asset.width == 1 && asset.height == 1)
                #expect(asset.isReferenced == !copy)
                #expect((asset.bookmarkData != nil) == !copy)
                if copy {
                    let path = try #require(asset.relativePath)
                    #expect(try Data(contentsOf: doc.storage.absoluteURL(for: path)) == Data(contentsOf: image))
                }
            }
        }
        await doc.close()
    }

    @Test("Opening a split clip follows relinks and resumes setup with the chosen application")
    func opening() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try source(at: root, folder: "A")
        let second = try source(at: root, folder: "B")
        let moved = try source(at: root, folder: "Moved")
        let doc = try ProjectDocument.create(at: root.appending(path: "Film.rxfilmstudio"))
        let context = doc.container.mainContext
        let a = try await MediaImporter.importCopy(url: first, kind: .video, name: "Studio", groupID: nil,
                                                    storage: doc.storage, context: context)
        let b = try await MediaImporter.importCopy(url: second, kind: .video, name: "Studio", groupID: nil,
                                                    storage: doc.storage, context: context)
        let ordinary = ImportedAsset(name: "Studio", kind: .video, originalPath: "Studio.mov")
        context.insert(ordinary)
        let sequence = SequenceProject(name: "Split")
        context.insert(sequence)
        let clip = Clip(source: a.dragItem.source, start: 0, duration: 2, sourceDuration: scene.duration)
        sequence.timeline = Timeline(width: 640, height: 360, fps: 24, tracks: [Track(kind: .video, name: "V1", clips: [clip])])
        try TimelineEditor.split(&sequence.timeline, clipID: clip.id, at: 1)
        try context.save()
        let split = try #require(sequence.timeline.allClips.last)
        let linked = try #require(BlenderWorkspace.linkedAsset(for: split.source, in: context))
        #expect(linked === a)
        #expect(BlenderWorkspace.linkedAsset(for: ordinary.clipSource, in: context) == nil)
        let state = EditorWindowState()
        state.selectedClipID = split.id
        let inspector = InspectorContext(document: doc, state: state, index: LibraryIndex(imported: [a, b, ordinary]),
                                         sequence: sequence, onRender: {})
        #expect((inspector.footage as? ImportedAsset) === linked)
        let app = BlenderInstallation(appURL: root.appending(path: "Chosen Blender.app"), version: "5.3.1")
        var selected: BlenderInstallation?
        var launches: [(URL, BlenderInstallation)] = []
        let workspace = BlenderWorkspace(resolveInstallation: { selected }) { url, installation in
            launches.append((url, installation))
        }
        workspace.perform(.open, on: linked)
        let request = try #require(workspace.setup)
        #expect(request.asset === linked && request.action == .open)
        #expect(launches.isEmpty)
        selected = app
        workspace.perform(request.action, on: request.asset)
        for _ in 0..<100 where launches.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(launches.first?.0.path == first.path)
        workspace.perform(.open, on: b)
        for _ in 0..<100 where launches.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(launches.last?.0.path == second.path)
        try FileManager.default.removeItem(at: first)
        workspace.perform(.open, on: linked)
        let missing = try #require(workspace.missing)
        #expect(missing.asset === a)
        workspace.relink(missing.asset, to: moved, then: missing.action)
        for _ in 0..<100 where launches.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(launches.map { $0.0.path } == [first.path, second.path, moved.path])
        #expect(launches.allSatisfy { $0.1 == app })
        #expect(BlenderWorkspace.linkedAsset(for: split.source, in: context)?.blenderSourceURL()?.path == moved.path)
        await doc.close()
    }

    @Test("A render preempts automatic scene reading and rejects a changed source before launching")
    func supersededInspection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try source(at: root, folder: "A")
        let doc = try ProjectDocument.create(at: root.appending(path: "Film.rxfilmstudio"))
        let context = doc.container.mainContext
        let asset = try await MediaImporter.importCopy(url: url, kind: .video, name: "Studio", groupID: nil,
                                                       storage: doc.storage, context: context)
        try context.save()
        let workspace = BlenderWorkspace(resolveInstallation: {
            BlenderInstallation(appURL: root.appending(path: "Unavailable Blender.app"), version: "5.3.1")
        })
        workspace.perform(.inspect, on: asset)
        #expect(workspace.inspecting == asset.id)
        workspace.perform(.render, on: asset)
        #expect(workspace.job?.asset === asset)
        try Data("Changed".utf8).write(to: url, options: .atomic)
        for _ in 0..<100 where workspace.job != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(workspace.inspecting == nil && workspace.job == nil)
        #expect(workspace.error?.contains("source or settings changed") == true)
        #expect(!asset.canDrag)
        workspace.error = nil
        workspace.perform(.render, on: asset)
        workspace.cancel()
        for _ in 0..<100 where workspace.job != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(workspace.job == nil && !workspace.progressVisible)
        #expect(workspace.error == nil)
        await doc.close()
    }

    @Test("Opening an incomplete package preserves Blender footage until its library returns")
    func missingStore() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = try ProjectDocument.create(at: root.appending(path: "Original.rxfilmstudio"))
        let partial = ProjectStorage(packageURL: root.appending(path: "Incomplete.rxfilmstudio"))
        let renders = partial.blenderFolder(for: UUID()).appending(path: "Renders")
        try FileManager.default.createDirectory(at: renders, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: doc.storage.metadataURL, to: partial.metadataURL)
        let movie = renders.appending(path: UUID().uuidString + ".mov")
        try Data([1, 2]).write(to: movie)
        #expect(throws: ProjectDocumentError.self) { try ProjectDocument.open(partial.packageURL) }
        #expect(!FileManager.default.fileExists(atPath: partial.storeURL.path))
        try Data().write(to: partial.storeURL)
        #expect(throws: ProjectDocumentError.self) { try ProjectDocument.open(partial.packageURL) }
        #expect(try Data(contentsOf: movie) == Data([1, 2]))
        await doc.close()
    }

    @Test("Separate bookmarks, render gate, pinned export, missing scene and project reopen")
    func assetLifecycle() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = try source(at: root, folder: "A"), b = try source(at: root, folder: "B")
        let package = root.appending(path: "Studio.rxfilmstudio")
        let doc = try ProjectDocument.create(at: package)
        let context = doc.container.mainContext
        #expect(MediaImportSheet.kind(of: a) == .video)
        #expect(MediaImportSheet.kind(of: root.appending(path: "scene.blend1")) == nil)
        let asset = try await MediaImporter.importCopy(url: a, kind: .video, name: "Studio", groupID: nil,
                                                       storage: doc.storage, context: context)
        let other = try await MediaImporter.importCopy(url: b, kind: .video, name: "Studio", groupID: nil,
                                                       storage: doc.storage, context: context)
        try context.save()
        let id = asset.id
        #expect(asset.blenderSourceURL()?.path == a.path)
        #expect(other.blenderSourceURL()?.path == b.path)
        #expect(asset.resolveURL() == nil)
        #expect(!asset.canDrag)
        #expect(!asset.dragItem.source.capabilities.contains(.drag))
        let fingerprint = try #require(BlenderFingerprint(a))
        var link = try #require(asset.blenderLink)
        link.apply(.init(active: scene, scenes: [scene], thumbnailURL: nil), fingerprint: fingerprint)
        try asset.setBlenderLink(link)
        let sequence = SequenceProject(name: "Preview")
        context.insert(sequence)
        let clip = Clip(source: asset.dragItem.source, start: 0, duration: 2, inPoint: 2, sourceDuration: scene.duration)
        sequence.timeline = Timeline(width: 640, height: 360, fps: 24, tracks: [Track(kind: .video, name: "V1", clips: [clip])])
        #expect(throws: BlenderFailure.self) { _ = try BlenderExportSnapshot(timeline: sequence.timeline, context: context) }
        try BlenderPublication.publish(result(doc.storage), to: asset, job: UUID(), fingerprint: fingerprint, expected: link, context: context)
        let first = try #require(asset.resolveURL())
        #expect(asset.canDrag)
        let cell = try #require(LibraryIndex(imported: [asset]).footage(for: asset.libraryItemID).first)
        #expect(cell.isTimelineDraggable && cell.previewFPS == 24 && cell.mediaURL == first)
        #expect(asset.dragItem.source.capabilities.isSuperset(of: [.drag, .cut, .duration, .speed, .reverse]))
        let snapshot = try BlenderExportSnapshot(timeline: sequence.timeline, context: context)
        #expect(snapshot.outdated.isEmpty)
        var resolver = DocumentMediaResolver(document: doc, width: 640, height: 360, fps: 24)
        resolver.blenderMovies = snapshot.media
        link = try #require(asset.blenderLink)
        // External resources can disappear while the .blend file stays unchanged.
        link.failure = "Missing texture"
        try asset.setBlenderLink(link)
        #expect(!link.needsRender)
        #expect(try BlenderExportSnapshot(timeline: sequence.timeline, context: context).outdated == ["Studio"])
        try context.save()
        let exporter = ModelContext(doc.container)
        let failed = try BlenderExportSnapshot(timeline: sequence.timeline, context: exporter)
        #expect(failed.outdated == ["Studio"])
        #expect(failed.media[id]?.fileURL == first)
        try BlenderPublication.publish(result(doc.storage), to: asset, job: UUID(), fingerprint: fingerprint, expected: link, context: context)
        let second = try #require(asset.resolveURL())
        #expect(first != second)
        #expect(try BlenderExportSnapshot(timeline: sequence.timeline, context: exporter).outdated.isEmpty)
        #expect(try await resolver.resolve(clip.source).fileURL == first)
        #expect(FileManager.default.fileExists(atPath: first.path))
        #expect(try await DocumentMediaResolver(document: doc, width: 640, height: 360, fps: 24).resolve(clip.source).fileURL == second)
        try Data([9]).write(to: a, options: .atomic)
        doc.blender.updateState(asset)
        #expect(doc.blender.status(asset) == "Source Changed")
        #expect(try BlenderExportSnapshot(timeline: sequence.timeline, context: context).outdated == ["Studio"])
        link = try #require(asset.blenderLink)
        let job = UUID()
        #expect(throws: BlenderFailure.self) {
            try BlenderPublication.publish(result(doc.storage), to: asset, job: job, fingerprint: fingerprint, expected: link, context: context)
        }
        #expect(!FileManager.default.fileExists(atPath: second.deletingLastPathComponent().appending(path: job.uuidString + ".mov").path))
        #expect(asset.resolveURL() == second)
        try FileManager.default.removeItem(at: a)
        doc.blender.updateState(asset)
        #expect(doc.blender.status(asset) == "Source Missing")
        #expect(asset.resolveURL() == second)
        let moved = try source(at: root, folder: "Moved")
        try asset.linkBlenderSource(moved)
        try context.save()
        let moviePath = try #require(doc.storage.relativePath(for: second))
        let movieBytes = try Data(contentsOf: second)
        let cut = sequence.timeline
        try #require(await doc.close())
        #expect(try Data(contentsOf: package.appending(path: moviePath)) == movieBytes)
        let reopened = try ProjectDocument.open(package)
        let restored = try #require(reopened.container.mainContext.fetch(FetchDescriptor<ImportedAsset>()).first { $0.id == id })
        #expect(restored.blenderSourceURL()?.path == moved.path)
        // Each editor session has its own staging directory. The movie's
        // package-relative identity and bytes must survive a reopened film.
        let restoredURL = try #require(restored.resolveURL())
        #expect(restoredURL == reopened.storage.absoluteURL(for: moviePath))
        #expect(try Data(contentsOf: restoredURL) == movieBytes)
        try FileManager.default.removeItem(at: restoredURL)
        #expect(!restored.canDrag)
        #expect(throws: BlenderFailure.self) { _ = try BlenderExportSnapshot(timeline: cut, context: reopened.container.mainContext) }
        await reopened.close()
    }
}
