import SwiftData
import SwiftUI
import AVKit

extension StoryboardWorkspace {
    func monitorSources() async {
        while !Task.isCancelled {
            var values: [UUID: String] = [:]
            for item in board.scenes {
                guard let take = item.selected, let id = take.source else { continue }
                if item.method == .sequence, let source = sequences.first(where: { $0.id == id }) {
                    values[take.id] = StoryboardMediaResolver.signature(source)
                }
                if item.method == .remotion, let source = animations.first(where: { $0.id == id }) {
                    values[take.id] = try? RemotionRenderService.currentHash(project: source, width: board.width, height: board.height,
                        fps: source.compositionFps, preserveAlpha: source.transparentBackground)
                }
            }
            if values != signatures { signatures = values }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    func review(_ item: StoryboardScene) -> [String] {
        var reasons = board.updates(item).map { "\($0.name) was updated." }
        if !item.candidates.isEmpty { reasons.append("New result available for comparison.") }
        if let selected = item.selected, selected.source != item.source.project, item.source.project != nil {
            reasons.append("Linked project changed. The approved movie stays in use until a replacement is approved.")
        }
        if let take = item.selected, let current = signatures[take.id], take.signature != current, item.source.ignoredSignature != current {
            reasons.append("\(item.method.rawValue) source or language changed.")
        }
        if !item.proposals.isEmpty { reasons.append("AI suggested edits to protected fields.") }
        return reasons
    }

    func issue(_ item: StoryboardScene) -> String? {
        guard item.selected != nil else { return "Select or produce footage." }
        guard let file = asset(item), let url = file.resolveURL(), FileManager.default.isReadableFile(atPath: url.path)
        else { return "Missing footage. Choose a replacement." }
        if file.kindEnum == .video && file.durationSeconds > 0 && item.source.trim + Double(item.frames) / Double(board.fps) > file.durationSeconds + 0.00001 {
            return "Footage too short. Shorten the scene, reduce trim or regenerate."
        }
        return nil
    }

    func state(_ item: StoryboardScene) -> (String, Color) {
        if let job = board.jobs.last(where: { $0.sceneID == item.id }) {
            switch job.state {
            case .running: return (job.method == .generate ? "Generating" : "Rendering", .blue)
            case .uncertain: return ("Blocked", .orange)
            case .failed: return ("Failed", .red)
            default: break
            }
        }
        if let request = queued(item), batch([item], requests: [request]).blocked[item.id] != nil { return ("Blocked", .orange) }
        if !review(item).isEmpty { return ("Needs Review", .orange) }
        if item.selected == nil { return ("Empty", .secondary) }
        return issue(item) == nil ? ("Ready", .green) : ("Blocked", .orange)
    }

    func badge(_ item: StoryboardScene) -> some View {
        let result = state(item)
        return HStack(spacing: 4) {
            Circle().fill(result.1).frame(width: 6, height: 6)
            Text(result.0).foregroundStyle(result.1)
        }.font(.caption.weight(.medium)).fixedSize()
    }

    @ViewBuilder func sceneInspector(_ item: StoryboardScene) -> some View {
        HStack {
            TextField("Scene title", text: field(item, \.title, .title)).font(.title3.bold()).textFieldStyle(.plain)
            badge(item)
        }
        HStack {
            TextField("Frames", value: field(item, \.frames, .frames), format: .number).frame(width: 78)
            Stepper("frames", value: field(item, \.frames, .frames), in: 1...86400 * board.fps)
            Spacer()
            Text("\(Double(item.frames) / Double(board.fps), specifier: "%.3f") s")
        }
        Picker("Method", selection: field(item, \.method, .method)) {
            ForEach(StoryboardMethod.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.pickerStyle(.segmented).labelsHidden()
        Text(item.selected?.label ?? "No selected result").font(.callout).foregroundStyle(.secondary)
        if !item.locks.isEmpty {
            Menu {
                ForEach(item.locks.sorted { $0.rawValue < $1.rawValue }, id: \.self) { lock in
                    Button("Unlock \(lock.rawValue)") { modify(item.id) { $0.locks.remove(lock) } }
                }
            } label: { Label(item.locks.map(\.rawValue).sorted().joined(separator: ", "), systemImage: "lock.fill") }
                .font(.caption)
        }
        if queued(item) != nil { Label("Queued for Refine", systemImage: "sparkles").foregroundStyle(.purple) }
        reviewPanel(item)
        Divider()
        TextField("Action", text: field(item, \.action, .action), axis: .vertical).lineLimit(2...5)
        TextField("Camera direction", text: field(item, \.camera, .camera), axis: .vertical).lineLimit(1...4)
        switch item.method {
        case .generate:
            Picker("Output", selection: field(item, \.source.video, .medium)) {
                Text("Still image").tag(false)
                Text("Video").tag(true)
            }.pickerStyle(.segmented)
            TextField("Generation prompt", text: field(item, \.source.prompt, .prompt), axis: .vertical).lineLimit(2...5)
            BoardModelPicker(title: "Image", capability: "image", catalog: catalog, model: field(item, \.source.imageModel, .imageModel))
            BoardModelPicker(title: "Video", capability: "video", catalog: catalog, model: field(item, \.source.videoModel, .videoModel))
            Text("Design references").font(.headline)
            ForEach(board.designs.filter { $0.approved != nil }) { design in
                Toggle(design.name, isOn: Binding(get: { item.pins[design.id] != nil }, set: { enabled in
                    modify(item.id, .references) { $0.pins[design.id] = enabled ? design.approvedID : nil }
                }))
            }
            Button("Choose Existing Artwork") { panel = .assets }
        case .sequence, .remotion:
            assetPicker(item)
            if let id = item.source.project {
                Button(item.method == .remotion ? "Open Remotion Project" : "Open Source Sequence") {
                    navigate(LibraryItemID(kind: item.method == .remotion ? .remotion : .sequence, id: id))
                }
            }
        case .video:
            Button("Choose Library Video…") { panel = .assets }
        }
        if item.method != .video {
            Button(item.method == .generate ? (item.selected == nil ? "Generate Scene" : "Regenerate Selected") : "Render Updated Version") {
                prepare([item], force: true)
            }.buttonStyle(.borderedProminent)
        }
        if let asset = asset(item) {
            if asset.kindEnum == .video {
                let duration = Double(item.frames) / Double(board.fps)
                Text("Source in / out").font(.headline)
                HStack {
                    TextField("In", value: field(item, \.source.trim, .trim), format: .number)
                    Text("→ \(item.source.trim + duration, specifier: "%.3f") s")
                }
                Slider(value: field(item, \.source.trim, .trim), in: 0...max(0.001, asset.durationSeconds - duration))
                Toggle("Source audio", isOn: field(item, \.source.audio, .audio))
            }
            Picker("Framing", selection: field(item, \.source.framing, .source)) {
                ForEach(StoryboardSource.Framing.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }
            if item.source.framing == .crop {
                Slider(value: field(item, \.source.zoom, .source), in: 1...4) { Text("Zoom") }
                Slider(value: field(item, \.source.offset, .source), in: -0.5...0.5) { Text("Pan") }
            }
        }
        Divider()
        Button("Compare Versions (\(item.sources.values.flatMap(\.takes).count))") { route = .compare(item) }
        Button("Refine…", systemImage: "sparkles") { refine = "inspector" }
            .popover(isPresented: Binding(get: { refine == "inspector" }, set: { if !$0 { refine = nil } })) {
                BoardRefinePopover(scene: item, asset: asset(item), storage: document.storage, catalog: catalog, existing: queued(item)) { request in
                    edit { $0.enqueue(request) }
                }
            }
    }

    @ViewBuilder func reviewPanel(_ item: StoryboardScene) -> some View {
        if let reason = issue(item), item.selected != nil { Text(reason).foregroundStyle(.orange) }
        if let pending = queued(item), let reason = batch([item], requests: [pending]).blocked[item.id] {
            Text(reason).foregroundStyle(.orange)
        }
        if let job = board.jobs.last(where: { $0.sceneID == item.id }), let detail = job.error {
            Text(detail).foregroundStyle(.orange)
            if job.state == .uncertain || job.state == .running {
                Button("Check Existing Work") { recover(job) }.disabled(work != nil)
            } else if job.state == .failed {
                Button("Retry") { prepare([item], requests: [job.request].compactMap { $0 }) }
            }
        }
        if !review(item).isEmpty {
            Text(review(item).joined(separator: "\n")).foregroundStyle(.orange)
            HStack {
                Button("Keep Current") {
                    modify(item.id) { value in
                        for design in board.updates(item) { value.ignoredDesigns[design.id] = design.approvedID }
                        if let take = value.selected {
                            value.source.ignoredSignature = signatures[take.id]
                            value.source.project = take.source
                        }
                        value.candidates = []
                        value.proposals = [:]
                    }
                }
                if !item.candidates.isEmpty { Button("Compare Versions") { route = .compare(item) } }
            }
            if !board.updates(item).isEmpty {
                Button("Use Updated Designs") {
                    modify(item.id, .references) { value in
                        for design in board.updates(item) { value.pins[design.id] = design.approvedID }
                    }
                }
            }
            ForEach(item.proposals.keys.sorted { $0.rawValue < $1.rawValue }, id: \.self) { key in
                let suggestion = item.proposals[key] ?? ""
                Text("AI Suggestion · \(key.rawValue)").font(.headline)
                Text(suggestion).textSelection(.enabled)
                HStack {
                    Button("Accept") { acceptSuggestion(item, key, suggestion) }
                    Button("Dismiss") { modify(item.id) { $0.proposals[key] = nil } }
                }
            }
        }
    }

    func acceptSuggestion(_ item: StoryboardScene, _ field: StoryboardScene.Field, _ value: String) {
        if field == .composition {
            do {
                let copy: RemotionProject
                if let source = animations.first(where: { $0.id == item.sources[.remotion]?.project }) {
                    copy = RemotionProjectService.duplicate(source, newName: source.name + " Revision", context: context)
                } else {
                    copy = RemotionProject(name: item.title)
                    context.insert(copy)
                }
                copy.compositionSource = value
                copy.activeLanguage = ""
                try RemotionCodeBuilder.writeComposition(project: copy, source: value)
                try context.save()
                modify(item.id, .source) {
                    $0.method = .remotion
                    $0.source.project = copy.id
                    $0.proposals[.composition] = nil
                    $0.proposals[.method] = nil
                }
            } catch { self.error = error.localizedDescription }
        } else {
            modify(item.id) {
                if field == .source, let method = $0.proposals[.method] {
                    try $0.apply(.method, value: method, board: board, suggestion: false)
                }
                if field == .source, $0.method == .sequence, sequences.contains(where: { $0.id.uuidString == value && $0.storyboardID == project.id }) {
                    throw BoardError("A storyboard cannot use its own assembled sequence.")
                }
                try $0.apply(field, value: value, board: board, suggestion: false)
            }
        }
    }

    @ViewBuilder func assetPicker(_ item: StoryboardScene) -> some View {
        switch item.method {
        case .video, .generate:
            Text("Library").font(.title3.bold())
            ForEach(assets.filter { $0.kindEnum == .video || (item.method == .generate && $0.kindEnum == .image) }) { file in
                Button {
                    accept(StoryboardTake(asset: file.id, label: file.name), for: item)
                } label: {
                    HStack {
                        BoardThumbnail(asset: file).frame(width: 85, height: 50)
                        Text(file.name).lineLimit(2)
                    }
                }.buttonStyle(.plain)
            }
            ForEach(videos) { movie in
                Button(movie.project?.name ?? movie.prompt) {
                    preserve(movie.videoURL, name: movie.project?.name ?? item.title, item: item, id: movie.id, source: nil, signature: nil)
                }
            }
        case .sequence:
            Picker("Sequence", selection: field(item, \.source.project, .source)) {
                Text("Choose…").tag(UUID?.none)
                ForEach(sequences.filter { $0.storyboardID != project.id }) { Text($0.name).tag(Optional($0.id)) }
            }
            ForEach(movies.filter { $0.sequenceID == item.source.project }) { movie in
                Button("Use \(movie.versionLabel) · \(movie.dimensionsLabel)") {
                    let signature = sequences.first { $0.id == movie.sequenceID }.map { $0.updatedAt > movie.createdAt ? "older" : StoryboardMediaResolver.signature($0) }
                    preserve(movie.videoURL, name: movie.versionLabel, item: item, id: movie.id, source: movie.sequenceID, signature: signature)
                }
            }
        case .remotion:
            Picker("Composition", selection: field(item, \.source.project, .source)) {
                Text("Choose…").tag(UUID?.none)
                ForEach(animations) { Text($0.name).tag(Optional($0.id)) }
            }
            ForEach(renders.filter { $0.projectID == item.source.project }) { movie in
                Button("Use \(movie.versionLabel) · \(movie.dimensionsLabel)") {
                    preserve(movie.videoURL, name: movie.versionLabel, item: item, id: movie.id, source: movie.projectID, signature: movie.sourceHash)
                }
            }
        }
    }

    func preserve(_ url: URL, name: String, item: StoryboardScene, id: UUID, source: UUID?, signature: String?) {
        run("Preserving footage") {
            let take = try await media.preserve(url, name: name, source: source, render: id, signature: signature)
            accept(take, for: item)
        }
    }

    func accept(_ take: StoryboardTake, for item: StoryboardScene) {
        modify(item.id, .source) { current in
            current.sources[item.method, default: .init()].takes.append(take)
            if current.method == item.method && current.selected == item.selected {
                current.select(take)
                current.source.trim = 0
            } else { current.candidates.append(take.id) }
        }
        panel = .inspector
    }

    func navigate(_ item: LibraryItemID) {
        preview.pause()
        document.storyboardLink = StoryboardLink(key: .init(document, project), item: item)
        open(id: EditorWindowID.value, value: document.packageURL)
    }

    func assemble(_ snapshot: StoryboardBoard, captured: Bool = false) {
        route = nil
        run("Validating and assembling scenes") {
            do {
                let sequence = try await StoryboardAssemblyService.assemble(project, in: document, snapshot: snapshot, finishCaptured: captured)
                navigate(.init(kind: .sequence, id: sequence.id))
            } catch is StoryboardAssemblyService.Changed { changed = snapshot }
        }
    }
}

struct BoardComparison: View {
    var asset: ImportedAsset?
    @State private var player: AVPlayer?
    var body: some View {
        Group {
            if let player { VideoPlayer(player: player) }
            else { BoardThumbnail(asset: asset) }
        }
        .frame(height: 175)
        .onAppear {
            if let asset, asset.kindEnum == .video, let url = asset.resolveURL() { player = AVPlayer(url: url) }
        }
        .onDisappear { player?.pause() }
    }
}
