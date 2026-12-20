import AVFoundation
import SwiftData
import SwiftUI
import Testing
import VideoEditorCore
@testable import film_workflow

@Suite("Film storyboards", .serialized) @MainActor
struct StoryboardTests {
    private func temporary() -> URL {
        let dir = ProcessInfo.processInfo.environment["STORYBOARD_FIXTURES"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent(UUID().uuidString + ".rxfilmstudio")
    }

    @Test func boundariesAndOverrides() throws {
        for frame in [0, 65, 123, 130, 131, 539] {
            #expect(StoryboardTiming.sampleTime(frame: frame, fps: 30, trim: 0).value == Int64(frame * 2000))
        }
        #expect(try StoryboardTiming.frames([0.051, 0.051, 0.051], fps: 30) == [2, 1, 2])
        #expect(throws: BoardError.self) { try StoryboardTiming.frames([0.01], fps: 30) }
        var data = StoryboardBoard()
        var scene = StoryboardScene(title: "Manual", frames: 120)
        scene.locks = [.title, .videoModel]
        for method in StoryboardMethod.allCases {
            scene.method = method
            let take = StoryboardTake(asset: UUID(), label: method.rawValue)
            scene.source.takes.append(take)
            scene.select(take)
        }
        for method in StoryboardMethod.allCases {
            scene.method = method
            #expect(scene.selected?.label == method.rawValue)
        }
        try scene.apply(.title, value: "Suggested", board: data, suggestion: true)
        #expect(scene.title == "Manual" && scene.proposals[.title] == "Suggested")
        data.scenes = [scene]
        try data.split(scene.id, at: 40)
        #expect(data.timing.total == 120)
        #expect(data.scenes[1].source.trim == 40.0 / 30)
        #expect(data.timing.at(40)?.id == data.scenes[1].id)
    }

    @Test func persistenceAndReferences() async throws {
        let url = temporary()
        let film = try ProjectDocument.create(at: url)
        let context = film.container.mainContext
        let project = try StoryboardProject(name: "Film")
        let other = try StoryboardProject(name: "Other")
        context.insert(project)
        context.insert(other)
        let version = StoryboardDesign.Version(description: "Yellow coat")
        let later = StoryboardDesign.Version(description: "Raincoat")
        var person = StoryboardDesign(kind: .character, name: "Courier", versions: [version, later], approvedID: version.id)
        var a = StoryboardScene(title: "Harbor", frames: 120)
        a.pins[person.id] = version.id
        a.source.video = true
        a.source.videoModel = "chosen"
        let b = StoryboardScene(title: "Ferry", frames: 90)
        try project.edit {
            $0.designs = [person]
            $0.scenes = [a, b]
            $0.enqueue(.init(sceneID: a.id, note: "First"))
            $0.enqueue(.init(sceneID: a.id, note: "Last", images: ["Media/Reference.jpg"], videoModel: "alternative"))
        }
        let before = project.board
        #expect(before.affected(by: person.id).map(\.id) == [a.id])
        person.name = "New name"
        person.approvedID = later.id
        try project.edit { $0.designs = [person] }
        #expect(project.board.updates(a).count == 1)
        try project.edit { $0.scenes[0].ignoredDesigns[person.id] = later.id }
        #expect(project.board.updates(project.board.scenes[0]).isEmpty)
        let saved = try project.read()
        await film.close()
        let reopened = try ProjectDocument.open(url)
        let boards = try reopened.container.mainContext.fetch(FetchDescriptor<StoryboardProject>())
        #expect(boards.count == 2)
        let result = try #require(boards.first { $0.name == "Film" })
        #expect(try result.read() == saved)
        #expect(result.board.queue.count == 1 && result.board.queue.first?.note == "Last")
        await reopened.close()
    }

    @Test func perSceneModels() throws {
        let models = ["one", "two"].map { PickableModel(id: $0, provider: "flowcy", displayName: $0, capability: "video", estimate: nil) }
        var data = StoryboardBoard()
        data.videoModel = "one"
        let version = StoryboardDesign.Version(description: "Courier")
        var design = StoryboardDesign(kind: .character, name: "First", versions: [version], approvedID: version.id)
        data.designs = [design]
        var a = StoryboardScene(title: "A", frames: 120)
        a.action = "Running"
        a.source.video = true
        a.pins[design.id] = version.id
        let storage = ProjectStorage(packageURL: temporary())
        var batch = BoardBatch(snapshot: data, catalog: models)
        let first = try batch.entry(a, request: nil, force: false, storage: storage)
        #expect(first.model == "one")
        design.name = "Renamed"
        batch.snapshot.designs = [design]
        #expect(try batch.entry(a, request: nil, force: false, storage: storage).key == first.key)
        a.source.videoModel = "two"
        batch.add(a, request: nil, force: false, storage: storage)
        #expect(batch.entries.first?.model == "two")
        a.id = UUID()
        a.frames = 29
        batch.add(a, request: nil, force: false, storage: storage)
        #expect(batch.blocked.count == 1 && batch.entries.count == 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STORYBOARD_FIXTURES"] != nil))
    func courierExport() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["STORYBOARD_FIXTURES"]))
        let url = temporary()
        let film = try ProjectDocument.create(at: url)
        let context = film.container.mainContext
        let media = StoryboardMediaResolver(document: film)
        var data = StoryboardBoard()
        data.width = 320
        data.height = 180
        let names = ["The courier", "Route map", "Harbor at dusk", "Ferry departure"]
        for (i, method) in StoryboardMethod.allCases.enumerated() {
            var scene = StoryboardScene(title: names[i], frames: [120, 90, 150, 180][i])
            scene.method = method
            let file = root.appendingPathComponent("\(i)." + (i == 0 ? "png" : "mp4"))
            let take: StoryboardTake
            if method == .remotion {
                let animation = RemotionProject(name: names[i])
                animation.compositionWidth = 320
                animation.compositionHeight = 180
                animation.compositionFps = 30
                animation.durationSeconds = 3
                animation.transparentBackground = true
                animation.compositionSource = """
                import {AbsoluteFill, useCurrentFrame} from 'remotion';
                export const COMPOSITION_WIDTH = 320;
                export const COMPOSITION_HEIGHT = 180;
                export const COMPOSITION_FPS = 30;
                export const COMPOSITION_DURATION_IN_FRAMES = 90;
                export const MyComposition = () => {
                    const frame = useCurrentFrame();
                    return <AbsoluteFill style={{backgroundColor: '#00ff00', marginLeft: 10}}>
                      <div style={{width: 16, height: 24, marginLeft: frame * 2, backgroundColor: 'white'}} />
                    </AbsoluteFill>;
                };
                """
                context.insert(animation)
                try RemotionCodeBuilder.writeComposition(project: animation, source: animation.compositionSource)
                scene.source.project = animation.id
                take = try await media.render(scene, board: data, owner: UUID()) { _ in }
                let hash = try RemotionRenderService.currentHash(project: animation, width: data.width, height: data.height, fps: 30, preserveAlpha: true)
                #expect(take.signature == hash)
                let copy = try media.asset(take.asset)
                #expect(copy.relativePath?.hasSuffix(".mov") == true)
                let current = try #require(RemotionRenderService.renders(for: animation, context: context).first)
                let referenced = try await media.preserve(current.videoURL, name: names[i], source: animation.id, render: current.id)
                #expect(referenced.asset == take.asset)
                animation.compositionSource = animation.compositionSource.replacingOccurrences(of: "#00ff00", with: "#ff0000")
                try RemotionCodeBuilder.writeComposition(project: animation, source: animation.compositionSource)
                let updated = try RemotionRenderService.currentHash(project: animation, width: data.width, height: data.height, fps: 30, preserveAlpha: true)
                #expect(take.signature != updated)
                RemotionRenderService.delete(current, context: context)
            } else if method == .sequence {
                let source = SequenceProject(name: names[i])
                let asset = try await media.preserve(file, name: "Ferry")
                let clip = Clip(source: ClipSource(id: DocumentMediaResolver.sourceID(.imported, asset.asset), kind: .video, displayName: "Ferry"),
                                start: 0, duration: 6, volume: 1)
                source.timeline = Timeline(id: source.id, width: 320, height: 180, fps: 30, tracks: [Track(kind: .video, name: "V1", clips: [clip])])
                context.insert(source)
                try context.save()
                scene.source.project = source.id
                take = try await media.render(scene, board: data, owner: UUID()) { _ in }
                let render = try #require(SequenceRenderService.renders(for: source, context: context).first)
                SequenceRenderService.delete(render, context: context)
            } else {
                take = try await media.preserve(file, name: names[i], kind: i == 0 ? .image : .video)
            }
            scene.source.takes.append(take)
            scene.select(take)
            scene.source.trim = i == 2 ? 0.5 : 0
            scene.source.audio = i == 2
            data.scenes.append(scene)
        }
        let board = try StoryboardProject(name: "Last Ferry", board: data)
        context.insert(board)
        try context.save()
        let id = board.id
        #expect(data.timing.spans.map(\.start) == [0, 120, 210, 360])
        #expect(data.timing.total == 540)
        for filename in ["audio.m4a", "absent.mov", "0.png"] {
            do {
                _ = try await media.preserve(root.appendingPathComponent(filename), name: filename)
                Issue.record("Invalid movie accepted")
            } catch {}
        }
        for i in 0...3 {
            var invalid = data
            if i == 0 { invalid.scenes[0].source.selectedID = nil }
            if i == 1 { invalid.scenes[3].source.trim = 10 }
            if i == 2 { invalid.scenes[1].source.audio = true }
            do {
                _ = try await StoryboardAssemblyService.assemble(board, in: film, snapshot: invalid, save: { _ in
                    #expect(i == 3)
                    throw BoardError("Simulated save failure")
                })
                Issue.record("Invalid assembly saved")
            } catch {}
        }
        let cancelled = Task { @MainActor in _ = try await StoryboardAssemblyService.assemble(board, in: film, snapshot: data) }
        cancelled.cancel()
        do { _ = try await cancelled.value; Issue.record("Cancelled assembly saved") } catch {}
        let remaining = try context.fetch(FetchDescriptor<SequenceProject>())
        #expect(remaining.count == 1 && remaining.first?.id == data.scenes[3].source.project)
        try board.edit { $0.style = "Revised" }
        do {
            _ = try await StoryboardAssemblyService.assemble(board, in: film, snapshot: data)
            Issue.record("Revision mismatch accepted")
        } catch is StoryboardAssemblyService.Changed {}
        let sequence = try await StoryboardAssemblyService.assemble(board, in: film, snapshot: data, finishCaptured: true)
        data = try board.read()
        #expect(sequence.timeline.allClips.map(\.volume) == [0, 0, 1, 0])
        #expect(sequence.timeline.allClips.map { DocumentMediaResolver.parse($0.source.id)?.1 } == data.scenes.map { $0.selected?.asset })
        #expect(sequence.timeline.allClips.map(\.start) == [0, 4, 7, 12])
        #expect(sequence.timeline.duration == 18)
        sequence.timeline.backgroundHex = "#012345"
        let next = try await StoryboardAssemblyService.assemble(board, in: film, snapshot: data)
        #expect(next.id != sequence.id && sequence.timeline.backgroundHex == "#012345")
        // A red background should show through the ten transparent columns of
        // the preserved ProRes animation after its original render is deleted.
        next.timeline.backgroundHex = "#ff0000"
        try context.save()
        let nextID = next.id
        await film.close()
        let reopened = try ProjectDocument.open(url)
        let restored = try #require(try reopened.container.mainContext.fetch(FetchDescriptor<SequenceProject>()).first { $0.id == nextID })
        #expect(restored.storyboardID == id)
        let movie = try await SequenceRenderService.render(sequence: restored, document: reopened, preset: .h264) { _ in }
        let output = root.appendingPathComponent("courier.mp4")
        if FileManager.default.fileExists(atPath: output.path) { try FileManager.default.removeItem(at: output) }
        try FileManager.default.copyItem(at: movie.videoURL, to: output)
        let file = AVURLAsset(url: output)
        let track = try #require(try await file.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: file)
        let frames = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(frames)
        #expect(reader.startReading())
        var index = 0
        var wrong: [Int] = []
        while let sample = frames.copyNextSampleBuffer() {
            let pixel = try #require(CMSampleBufferGetImageBuffer(sample))
            CVPixelBufferLockBaseAddress(pixel, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(pixel)).assumingMemoryBound(to: UInt8.self)
            let offset = 90 * CVPixelBufferGetBytesPerRow(pixel) + 160 * 4
            let rgb = [base[offset + 2], base[offset + 1], base[offset]].map { $0 > 128 }
            let expected = [index < 120 || index >= 360, (120..<210).contains(index) || index >= 360, (210..<360).contains(index)]
            if rgb != expected || abs(CMSampleBufferGetPresentationTimeStamp(sample).seconds - Double(index) / 30) > 0.001 { wrong.append(index) }
            let row = 10 * CVPixelBufferGetBytesPerRow(pixel)
            if (120..<210).contains(index) {
                let edge = row + 4 * 4
                let start = row + (10 + 2 * (index - 120)) * 4
                if base[edge + 2] < 180 || base[edge + 1] > 64 ||
                    base[start] < 128 || base[start - 4] > 128 { wrong.append(index) }
            } else if index >= 210 {
                var marker = 0
                for bit in 0..<9 where base[row + (20 * bit + 10) * 4 + 1] > 128 { marker |= 1 << bit }
                let sourceFrame = index < 360 ? (index - 210 + 15) * 2000 / 1001 : (index - 360) * 24 / 30
                if marker != sourceFrame { wrong.append(index) }
            }
            index += 1
        }
        #expect(index == 540)
        #expect(wrong.isEmpty)
        #expect(abs((try await track.load(.timeRange)).duration.seconds - 18) < 0.001)
        await reopened.close()
    }
}

extension StoryboardTests {
    @Test func agentQueueAndLateResults() async throws {
        let film = try ProjectDocument.create(at: temporary())
        let context = film.container.mainContext
        let required = MCPStoryboardHandlers.descriptors.map(\.name)
        #expect(required.count == 11)
        #expect(Set(required).isSubset(of: Set(AgentToolPolicy.toolNames(policy: .review))))
        let project = try StoryboardProject(name: "Agent")
        context.insert(project)
        let agent = StoryboardCoordinator(document: film, project: project)
        func call(_ name: String, _ args: [String: Any]) async throws {
            var args = args
            args["storyboard_id"] = project.id.uuidString
            _ = try await MCPStoryboardHandlers.handle("storyboard_" + name, args, container: film.container)
        }
        try await call("scene_update", ["title": "Opening", "frames": 120])
        try await call("scene_update", ["title": "Ending", "frames": 180])
        let scene = project.board.scenes[0]
        let ending = project.board.scenes[1]
        try await call("scene_reorder", ["scene_ids": [ending.id.uuidString, scene.id.uuidString]])
        #expect(project.board.scenes.first?.id == ending.id)
        try await call("scene_set_model", ["scene_id": scene.id.uuidString, "videoModel": "example"])
        #expect(project.board.scenes.last?.source.videoModel == "example")
        try await call("refine_queue", ["scene_id": scene.id.uuidString, "note": "Low angle"])
        let snapshot = try project.read()
        let request = try #require(snapshot.queue.first)
        let job = StoryboardJob(sceneID: scene.id, revision: snapshot.revision, method: .generate, model: "one", key: "example", request: request)
        let approved = StoryboardTake(asset: UUID(), label: "Manual")
        let candidate = StoryboardTake(asset: UUID(), label: "Proposed")
        try project.edit {
            $0.jobs.append(job)
            $0.scenes[1].source.takes.append(approved)
            $0.scenes[1].select(approved)
            $0.scenes[1].locks.insert(.title)
        }
        try await call("scene_update", ["scene_id": scene.id.uuidString, "title": "New"])
        try await call("refine_queue", ["scene_id": scene.id.uuidString, "note": "Keep the parcel"])
        try agent.complete(job, take: candidate)
        let final = try project.read()
        #expect(final.scenes[1].selected == approved)
        #expect(final.scenes[1].proposals[.title] == "New")
        #expect(final.scenes[1].alternatives.first?.revision == snapshot.revision)
        #expect(final.queue.first?.note == "Keep the parcel")
        #expect(final.jobs.first?.state == .completed)
        #expect(try StoryboardMediaResolver.deletionConflict(.init(kind: .imported, id: approved.asset), in: context) != nil)
        await film.close()
    }

    @Test func animatic() async throws {
        var data = StoryboardBoard()
        data.scenes = StoryboardMethod.allCases.map { .init(title: $0.rawValue, frames: 3, method: $0) }
        let player = StoryboardPreviewSession()
        player.play(board: data, assets: [])
        try await Task.sleep(for: .milliseconds(600))
        #expect(!player.playing && player.frame == 11)
        for span in data.timing.spans {
            player.detail = span.id
            player.seek(span.start, board: data, assets: [])
            player.play(board: data, assets: [])
            try await Task.sleep(for: .milliseconds(180))
            #expect(player.frame == span.end - 1 && !player.playing)
        }
    }

    @Test func windowIdentityAndUndo() async throws {
        let film = try ProjectDocument.create(at: temporary())
        let first = try StoryboardProject(name: "Film")
        let second = try StoryboardProject(name: "Film")
        film.container.mainContext.insert(first)
        film.container.mainContext.insert(second)
        let key = StoryboardWindowKey(film, first)
        #expect(key == StoryboardWindowKey(film, first))
        #expect(key != StoryboardWindowKey(film, second))
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        try first.edit(undo: undo) { $0.scenes.append(.init(title: "One", frames: 60)) }
        undo.endUndoGrouping()
        undo.undo()
        #expect(first.board.scenes.isEmpty)
        undo.redo()
        #expect(first.board.scenes.count == 1)
        #expect(second.board.scenes.isEmpty)
        await film.close()
    }
}

extension StoryboardTests {
    @Test func preStoryboardDocument() async throws {
        let root = temporary()
        let storage = ProjectStorage(packageURL: root)
        try storage.ensureDirectories()
        let metadata = DocumentMetadata(id: UUID(), formatVersion: DocumentMetadata.currentFormatVersion,
                                        createdAt: .now, appVersion: "1")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(metadata).write(to: storage.metadataURL)
        let id = UUID()
        try autoreleasepool {
            let legacy = Schema([SequenceProject.self, ImportedAsset.self])
            let container = try ModelContainer(for: legacy, configurations: [ModelConfiguration(schema: legacy, url: storage.storeURL)])
            let file = ImportedAsset(name: "Poster", kind: .image, originalPath: "")
            file.id = id
            file.relativePath = try storage.saveImage(Data([1, 2, 3]), fileExtension: "png")
            let sequence = SequenceProject(name: "Existing timeline")
            container.mainContext.insert(file)
            container.mainContext.insert(sequence)
            try container.mainContext.save()
        }
        let opened = try ProjectDocument.open(root)
        let context = opened.container.mainContext
        #expect(try context.fetch(FetchDescriptor<StoryboardProject>()).isEmpty)
        context.insert(try StoryboardProject(name: "Added"))
        try context.save()
        await opened.close()
        let reopened = try ProjectDocument.open(root)
        let restored = reopened.container.mainContext
        #expect(try restored.fetch(FetchDescriptor<StoryboardProject>()).first?.name == "Added")
        #expect(try restored.fetch(FetchDescriptor<SequenceProject>()).first?.name == "Existing timeline")
        let file = try #require(try restored.fetch(FetchDescriptor<ImportedAsset>()).first)
        #expect(file.id == id)
        let url = try #require(file.resolveURL())
        #expect(try Data(contentsOf: url) == Data([1, 2, 3]))
        await reopened.close()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["STORYBOARD_FIXTURES"] != nil))
    func directorAndGeneration() async throws {
        let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["STORYBOARD_FIXTURES"]))
        let film = try ProjectDocument.create(at: temporary())
        let context = film.container.mainContext
        var board = StoryboardBoard()
        board.width = 320
        board.height = 180
        board.brief = "A courier races to the ferry."
        let project = try StoryboardProject(name: "Courier", board: board)
        context.insert(project)
        try context.save()
        let catalog = ["chat", "image", "video", "video"].enumerated().map { index, value in
            PickableModel(id: "model/\(index)", provider: "flowcy", displayName: value, capability: value, estimate: nil)
        }
        var coordinator = StoryboardCoordinator(document: film, project: project)
        var calls = 0
        coordinator.chat = { payload in
            let request = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
            #expect(request["model"] as? String == "model/0")
            calls += 1
            let text: String
            if calls == 1 {
                text = #"{"designs":[{"name":"Courier","kind":"Characters","description":"Yellow raincoat"}]}"#
            } else if calls == 2 {
                text = #"{"scenes":[{"title":"Quay","seconds":4,"action":"Run","references":["Courier"],"medium":"image"},{"title":"Map","seconds":3,"action":"Trace route","medium":"video","videoModel":"model/2"},{"title":"Crossing","seconds":3,"action":"Sail","medium":"video","videoModel":"model/3"}]}"#
            } else {
                let shots = project.board.scenes.map { ["id": $0.id.uuidString, "prompt": $0.action + " with warm lighting"] }
                text = String(decoding: try JSONSerialization.data(withJSONObject: ["scenes": shots]), as: UTF8.self)
            }
            return try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": text]]]])
        }
        coordinator.generateImage = { prompt, model, _, _ in
            #expect(model == "model/1")
            return try ImageGenResult(imageData: Data(contentsOf: root.appendingPathComponent("0.png")), fileExtension: "png")
        }
        var submitted: [String] = []
        coordinator.generateVideo = { generator, context, _ in
            submitted.append(generator.googleModel)
            if submitted.count == 2 { throw VideoGenError.jobFailed("Controlled failure") }
            let path = try film.storage.copyFile(from: root.appendingPathComponent("1.mp4"), kind: .videos, fallbackExtension: "mp4")
            let movie = GeneratedVideo(videoFilePath: path, prompt: generator.prompt, modelID: generator.googleModel,
                                       providerName: "controlled", project: generator)
            context.insert(movie)
            try context.save()
            return movie
        }
        _ = try await coordinator.plan(BoardBatch(snapshot: board, instruction: "", isPlanningDesigns: true, catalog: catalog))
        #expect(project.board.scenes.isEmpty)
        try project.edit { $0.designs[0].approvedID = $0.designs[0].versions.first?.id }
        _ = try await coordinator.plan(BoardBatch(snapshot: project.board, instruction: "", catalog: catalog))
        #expect(project.board.scenes.count == 3)
        #expect(project.board.scenes[0].pins.count == 1)
        try project.edit { data in
            for scene in data.scenes { data.enqueue(.init(sceneID: scene.id, note: "Warmer")) }
        }
        func pending() -> BoardBatch {
            var batch = BoardBatch(snapshot: project.board, catalog: catalog)
            for scene in project.board.scenes {
                guard let request = project.board.queue.first(where: { $0.sceneID == scene.id }) else { continue }
                batch.add(scene, request: request, force: false, storage: film.storage)
            }
            return batch
        }
        do {
            try await coordinator.run(pending()) { _, _ in }
            Issue.record("Expected partial failure")
        } catch { #expect(error.localizedDescription.contains("Controlled failure")) }
        #expect(project.board.queue.count == 1)
        #expect(project.board.scenes.allSatisfy { $0.selected == nil })
        #expect(submitted == ["model/2", "model/3"])
        try await coordinator.run(pending()) { _, _ in }
        #expect(submitted == ["model/2", "model/3", "model/3"])
        #expect(project.board.queue.isEmpty)
        try project.edit { data in
            for i in data.scenes.indices {
                let candidate = try #require(data.scenes[i].alternatives.first)
                data.scenes[i].select(candidate)
            }
        }
        let assembled = try await StoryboardAssemblyService.assemble(project, in: film, snapshot: project.board)
        #expect(assembled.timeline.duration == 10)
        await film.close()
    }
}
