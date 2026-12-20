import SwiftData
import SwiftUI

enum BoardTab: String, CaseIterable { case designs = "Designs", scenes = "Scenes", preview = "Preview" }
enum BoardPanel: String, CaseIterable { case inspector = "Inspector", assistant = "Assistant", assets = "Assets" }
enum BoardRoute: Identifiable {
    case design(StoryboardDesign), scene(StoryboardScene), compare(StoryboardScene), history, defaults, assembly, batch(BoardBatch)
    var id: String {
        switch self {
        case .design: "design"
        case .scene: "scene"
        case .compare: "compare"
        case .history: "history"
        case .defaults: "defaults"
        case .assembly: "assembly"
        case .batch: "batch"
        }
    }
}

struct StoryboardWorkspace: View {
    let document: ProjectDocument
    @Bindable var project: StoryboardProject
    @Environment(\.openWindow) var open
    @Environment(\.undoManager) var undo
    @Environment(\.modelContext) var context
    @Query(sort: \ImportedAsset.name) var assets: [ImportedAsset]
    @Query var videos: [GeneratedVideo]
    @Query var sequences: [SequenceProject]
    @Query var animations: [RemotionProject]
    @Query var movies: [SequenceRender]
    @Query var renders: [RemotionRender]
    @State var tab = BoardTab.designs
    @State var panel = BoardPanel.inspector
    @State var expanded = true
    @State var preview = StoryboardPreviewSession()
    @State var designID: UUID?
    @State var designVersion: UUID?
    @State var route: BoardRoute?
    @State var refine: String?
    @State var removing: StoryboardScene?
    @State var removingDesign: StoryboardDesign?
    @State var replacement: StoryboardDesign?
    @State var affected = Set<UUID>()
    @State var catalog: [PickableModel] = []
    @State var error: String?
    @State var status: String?
    @State var progress: Double?
    @State var work: Task<Void, Never>?
    @State var changed: StoryboardBoard?
    @State var resolving: StoryboardJob?
    @State var message = ""
    @State var previous = BoardTab.scenes
    @State var reply = ""
    @State var signatures: [UUID: String] = [:]

    var board: StoryboardBoard { project.board }
    var scene: StoryboardScene? {
        let data = board
        let id = data.timing.at(preview.frame)?.id
        return data.scenes.first { $0.id == id }
    }
    var design: StoryboardDesign? { board.designs.first { $0.id == designID } ?? board.designs.first }
    var media: StoryboardMediaResolver { .init(document: document) }
    func asset(_ scene: StoryboardScene) -> ImportedAsset? { assets.first { $0.id == scene.selected?.asset } }
    func queued(_ scene: StoryboardScene) -> StoryboardRefinement? { board.queue.first { $0.sceneID == scene.id } }

    func edit(_ update: (inout StoryboardBoard) throws -> Void) {
        do { try project.edit(undo: undo, update) } catch { self.error = error.localizedDescription }
    }
    func modify(_ id: UUID, _ field: StoryboardScene.Field? = nil, _ change: (inout StoryboardScene) throws -> Void) {
        edit { data in
            guard let index = data.scenes.firstIndex(where: { $0.id == id }) else { return }
            try change(&data.scenes[index])
            if let field { data.scenes[index].locks.insert(field) }
        }
    }
    func field<T>(_ scene: StoryboardScene, _ key: WritableKeyPath<StoryboardScene, T>, _ lock: StoryboardScene.Field) -> Binding<T> {
        Binding(get: { board.scenes.first { $0.id == scene.id }?[keyPath: key] ?? scene[keyPath: key] },
                set: { value in modify(scene.id, lock) { $0[keyPath: key] = value } })
    }
    func run(_ title: String, _ task: @escaping () async throws -> Void) {
        guard work == nil else { return }
        status = title
        work = Task { @MainActor in
            defer { status = nil; progress = nil; work = nil }
            do { try await task() }
            catch is CancellationError {}
            catch { self.error = error.localizedDescription }
        }
    }

    var layout: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                canvas.frame(maxWidth: .infinity, maxHeight: .infinity)
                if expanded {
                    Divider()
                    VStack(spacing: 0) {
                        Picker("Panel", selection: $panel) {
                            ForEach(BoardPanel.allCases, id: \.self) { Text($0.rawValue) }
                        }.labelsHidden().pickerStyle(.segmented).padding(12)
                        Divider()
                        ScrollView {
                            VStack(alignment: .leading, spacing: 13) {
                                switch panel {
                                case .inspector:
                                    if tab == .designs { designInspector }
                                    else if let scene { sceneInspector(scene) }
                                    else { Text("Select a scene to edit it.").foregroundStyle(.secondary) }
                                case .assistant: assistant
                                case .assets: if let scene { assetPicker(scene) } else { Text("Add a scene first.") }
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                        }
                    }.frame(width: 328).background(.background.secondary)
                }
            }
            Divider()
            timeline
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .preferredColorScheme(.dark)
        .overlay(alignment: .top) { activity }
        .sheet(item: $route) { sheet in sheetBody(sheet) }
        .boardError($error)
    }

    var confirmations: some View {
        layout
        .confirmationDialog("Remove \(removing?.title ?? "scene") and its queued work?", isPresented: presented($removing), presenting: removing) { item in
            Button("Remove Scene", role: .destructive) {
                edit { data in data.scenes.removeAll { $0.id == item.id }; data.queue.removeAll { $0.sceneID == item.id } }
                preview.detail = nil
            }
        }
        .confirmationDialog("Remove design and its references?", isPresented: presented($removingDesign), presenting: removingDesign) { item in
            Button("Remove Design", role: .destructive) {
                edit { data in
                    data.designs.removeAll { $0.id == item.id }
                    for i in data.scenes.indices { data.scenes[i].pins[item.id] = nil }
                }
            }
        } message: { item in Text(dependents(item)) }
    }

    var alerts: some View {
        confirmations
        .confirmationDialog("Have you checked that there is no recoverable result?", isPresented: presented($resolving), presenting: resolving) { job in
            Button("Mark Unresolved Job as Failed", role: .destructive) {
                var updated = job
                updated.state = .failed
                updated.error = "Marked as failed after checking provider history."
                do { try coordinator.update(updated) } catch { self.error = error.localizedDescription }
            }
        } message: { _ in
            Text("Only mark it failed after checking provider history. Retrying can charge you again.")
        }
        .alert("Design updated", isPresented: presented($replacement), presenting: replacement) { item in
            Button("Review Affected Scenes") {
                affected = Set(board.affected(by: item.id).map(\.id))
                tab = .scenes
                if let first = board.affected(by: item.id).first { select(first) }
            }
            Button("Regenerate Affected") { regenerate(item) }
            Button("Later", role: .cancel) {}
        } message: { item in Text(dependents(item)) }
        .alert("Storyboard changed during assembly", isPresented: presented($changed), presenting: changed) { snapshot in
            Button("Finish Captured Revision") { assemble(snapshot, captured: true) }
            Button("Restart") { assemble(board) }
            Button("Cancel", role: .cancel) {}
        }
    }

    var body: some View {
        alerts
        .onChange(of: project.data, initial: true) { _, _ in
            if let id = preview.detail, let span = board.timing.spans.first(where: { $0.id == id }) {
                preview.frame = min(max(preview.frame, span.start), span.end - 1)
            }
            preview.seek(preview.frame, board: board, assets: assets)
            if let id = preview.detail, !board.scenes.contains(where: { $0.id == id }) { preview.detail = nil }
        }
        .onChange(of: tab) { _, new in
            if new != .preview { preview.pause() }
            if new == .designs { panel = .inspector }
        }
        .task(id: document.storyboardIntent?.id) {
            catalog = (try? await BackendModelCatalog.shared.models()) ?? []
            guard !Task.isCancelled, let intent = document.storyboardIntent, intent.boardID == project.id else { return }
            defer { document.storyboardIntent = nil }
            if let id = intent.design, let entry = board.designs.first(where: { $0.id == id }), let version = entry.versions.last {
                prepareDesign(entry, version)
            } else if intent.refine {
                prepare(board.scenes.filter { queued($0) != nil }, requests: board.queue)
            } else {
                prepare(board.scenes.filter { intent.scenes.isEmpty ? $0.selected == nil : intent.scenes.contains($0.id) }, force: !intent.scenes.isEmpty)
            }
        }
        .task {
            for job in board.jobs where job.state == .running || job.state == .uncertain {
                guard !Task.isCancelled else { return }
                if let generator = try? coordinator.generator(job),
                   generator.pendingJobID != nil || !generator.generatedFiles.isEmpty {
                    status = "Checking previous video request"
                    do { try await coordinator.recover(job) { progress = $0 } }
                    catch { self.error = error.localizedDescription }
                    status = nil
                    progress = nil
                } else if job.state == .running {
                    var interrupted = job
                    interrupted.state = job.method == .generate ? .uncertain : .failed
                    interrupted.error = "Production was interrupted. Check existing work before retrying."
                    do { try coordinator.update(interrupted) } catch { self.error = error.localizedDescription }
                }
            }
        }
        .task { await monitorSources() }
        .onChange(of: project.saveError) { _, failure in if let failure { error = failure } }
        .onDisappear(perform: cleanup)
    }

    func cleanup() {
        preview.pause()
        work?.cancel()
    }

    func presented<T>(_ binding: Binding<T?>) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue != nil }, set: { if !$0 { binding.wrappedValue = nil } })
    }

    @ViewBuilder var activity: some View {
        if let status {
            HStack {
                if let progress {
                    ProgressView(value: progress).frame(width: 100)
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                } else { ProgressView().controlSize(.small) }
                Text(status)
                Button("Cancel") { work?.cancel() }
            }.padding(10).background(.regularMaterial, in: Capsule()).padding(.top, 44)
        }
    }

    var header: some View {
        HStack(spacing: 14) {
            if preview.detail != nil {
                Button("Return to Storyboard", systemImage: "chevron.left", action: leaveDetail)
                Text(scene?.title ?? "").font(.headline).lineLimit(1)
            } else {
                Picker("Workspace", selection: $tab) {
                    ForEach(BoardTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 278)
            }
            Spacer()
            Button("Models", systemImage: "slider.horizontal.3") { route = .defaults }
            Button { route = .history } label: { Image(systemName: "clock.arrow.circlepath") }.help("Revision history")
            Button { panel = .assistant; expanded = true } label: {
                Label("Refine Queue (\(board.queue.count))", systemImage: "sparkles")
                    .foregroundStyle(board.queue.isEmpty ? Color.primary : .purple)
            }
            Button("Create Video", systemImage: "film") { route = .assembly }
                .buttonStyle(.borderedProminent).disabled(board.scenes.isEmpty)
            Button { expanded.toggle() } label: { Image(systemName: "sidebar.right") }
        }.padding(.horizontal, 18).padding(.vertical, 12)
    }

    @ViewBuilder var canvas: some View {
        switch tab {
        case .designs: designsGrid
        case .scenes: sceneGrid
        case .preview:
            if let scene {
                BoardStage(scene: scene, board: board, asset: asset(scene), session: preview)
                    .padding(18).frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.55))
            } else { emptyScenes }
        }
    }

    var emptyScenes: some View {
        ContentUnavailableView {
            Label("Plan your first scene", systemImage: "film.stack")
        } description: {
            Text("Start with a shot or plan the film from approved designs.")
        } actions: {
            addScene
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    var addScene: some View {
        Button("Add Scene", systemImage: "plus") {
            route = .scene(StoryboardScene(title: "Scene \(board.scenes.count + 1)", frames: board.fps * 4))
        }
    }

    var sceneGrid: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(board.scenes.count) scenes").font(.title2.bold())
                Spacer()
                if !affected.isEmpty { Button("Show All") { affected = [] } }
                Button("Plan Scenes") { plan(designs: false) }
                Button("Generate Missing") { prepare(board.scenes.filter { $0.selected == nil }) }
                addScene
            }.padding(18)
            if board.scenes.isEmpty {
                emptyScenes
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320, maximum: 560), spacing: 18)], spacing: 18) {
                        ForEach(Array(board.scenes.enumerated()), id: \.element.id) { index, item in
                            if affected.isEmpty || affected.contains(item.id) {
                                clip(item, index: index, strip: false)
                                    .draggable(item.id.uuidString)
                                    .dropDestination(for: String.self) { ids, _ in
                                        guard let first = ids.first, let id = UUID(uuidString: first) else { return false }
                                        reorder(id, to: index)
                                        return true
                                    }
                            }
                        }
                    }.padding([.horizontal, .bottom], 18)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    func reorder(_ id: UUID, to index: Int) {
        edit { data in
            guard let from = data.scenes.firstIndex(where: { $0.id == id }), data.scenes.indices.contains(index) else { return }
            let item = data.scenes.remove(at: from)
            data.scenes.insert(item, at: index)
        }
        if let item = board.scenes.first(where: { $0.id == id }) { select(item) }
    }

    func select(_ item: StoryboardScene) {
        guard let span = board.timing.spans.first(where: { $0.id == item.id }) else { return }
        preview.seek(span.start, board: board, assets: assets)
        if tab == .designs { tab = .scenes }
    }

    func enter(_ item: StoryboardScene) {
        preview.returnFrame = preview.frame
        previous = tab
        select(item)
        preview.detail = item.id
        tab = .preview
        expanded = true
        panel = .inspector
    }

    func leaveDetail() {
        preview.detail = nil
        tab = previous
        preview.seek(preview.returnFrame, board: board, assets: assets)
    }

    func togglePlay() {
        if preview.playing { preview.pause() }
        else {
            tab = .preview
            preview.play(board: board, assets: assets)
        }
    }

    var timeline: some View {
        VStack(spacing: 9) {
            HStack(spacing: 12) {
                Button(action: togglePlay) { Image(systemName: preview.playing ? "pause.fill" : "play.fill") }
                    .keyboardShortcut(.space, modifiers: []).disabled(board.scenes.isEmpty)
                Text(time(preview.frame) + " / " + time(board.timing.total)).monospacedDigit()
                Text("\(board.fps) fps").foregroundStyle(.secondary)
                Spacer()
                Text(preview.detail == nil ? "Double-click for scene detail · Right-click to refine" : "Scene detail · Drag to scrub or split at the playhead")
                    .foregroundStyle(.secondary).font(.callout)
                if let item = scene {
                    Button("Split", systemImage: "scissors") { split(item) }.disabled(preview.frame == board.timing.at(preview.frame)?.start)
                }
                addScene
            }
            if !board.scenes.isEmpty { strip.frame(height: 109) }
        }.padding(.horizontal, 18).padding(.vertical, 12).background(.black.opacity(0.2))
    }

    func time(_ frame: Int) -> String {
        let fps = board.fps
        return String(format: "%02d:%02d:%02d", frame / fps / 60, frame / fps % 60, frame % fps)
    }

    var strip: some View {
        let data = board
        let spans = data.timing.spans.filter { preview.detail == nil || $0.id == preview.detail }
        let total = max(1, spans.reduce(0) { $0 + $1.frames })
        let start = spans.first?.start ?? 0
        return GeometryReader { geo in
            let width = max(geo.size.width, Double(total) / Double(data.fps) * 45)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    VStack(spacing: 0) {
                        Rectangle().fill(.white.opacity(0.08)).frame(height: 16).overlay {
                            HStack { ForEach(0..<20, id: \.self) { _ in Divider(); Spacer() } }
                        }
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                            preview.seek(start + max(0, min(total - 1, Int(drag.location.x / width * Double(total)))),
                                         board: data, assets: assets)
                        })
                        HStack(spacing: 0) {
                            ForEach(spans) { span in
                                if let i = data.scenes.firstIndex(where: { $0.id == span.id }) {
                                    clip(data.scenes[i], index: i, strip: true)
                                        .frame(width: width * Double(span.frames) / Double(total), height: 90)
                                        .clipped().id(span.id)
                                }
                            }
                        }
                    }
                    .frame(width: width)
                    .overlay(alignment: .topLeading) {
                        Rectangle().fill(.yellow).frame(width: 2).overlay(alignment: .top) {
                            Image(systemName: "arrowtriangle.down.fill").foregroundStyle(.yellow)
                        }.offset(x: width * Double(preview.frame - start) / Double(total)).allowsHitTesting(false)
                    }
                }
                .onChange(of: scene?.id) { _, id in if preview.playing, let id { proxy.scrollTo(id, anchor: .center) } }
            }
        }
    }

    func clip(_ item: StoryboardScene, index: Int, strip: Bool) -> some View {
        let key = (strip ? "strip" : "grid") + item.id.uuidString
        let active = scene?.id == item.id
        return VStack(alignment: .leading, spacing: 0) {
            BoardThumbnail(asset: asset(item))
                .frame(height: strip ? 59 : 165)
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 5) {
                        Text(String(format: "%02d", index + 1)).bold()
                        if !strip { Label(item.method.rawValue, systemImage: item.method.symbol) }
                        if queued(item) != nil {
                            Label("Queued for Refine", systemImage: "sparkles").font(.caption2)
                                .padding(4).background(.purple, in: Capsule())
                        }
                    }.padding(5).background(.black.opacity(0.68), in: .rect(cornerRadius: 5)).padding(6).lineLimit(1)
                }
                .overlay(alignment: .bottomTrailing) {
                    Text("\(Double(item.frames) / Double(board.fps), specifier: "%.2f")s")
                        .monospacedDigit().padding(4).background(.black.opacity(0.7), in: .rect(cornerRadius: 4)).padding(5)
                }
            HStack {
                Text(item.title).font(.headline).lineLimit(1)
                Spacer()
                badge(item)
            }.padding(strip ? 6 : 10)
            if !strip {
                Text([item.action, item.camera].filter { !$0.isEmpty }.joined(separator: " · "))
                    .lineLimit(2, reservesSpace: true).foregroundStyle(.secondary).padding(.horizontal, 10)
                HStack {
                    Text(board.designs.filter { item.pins[$0.id] != nil }.map(\.name).joined(separator: " · ")).lineLimit(1)
                    Spacer()
                    Text(item.selected?.label ?? "No take").lineLimit(1)
                    Button("Refine…") { refine = key }.controlSize(.small)
                }.font(.caption).padding(10)
            }
        }
        .background(active ? Color.accentColor.opacity(0.18) : .white.opacity(0.06))
        .clipShape(.rect(cornerRadius: strip ? 5 : 10))
        .overlay { RoundedRectangle(cornerRadius: strip ? 5 : 10).strokeBorder(active ? Color.accentColor : .white.opacity(0.13), lineWidth: active ? 2 : 1) }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if preview.detail == nil { enter(item) } }
        .onTapGesture { select(item) }
        .contextMenu { sceneMenu(item, key: key) }
        .popover(isPresented: Binding(get: { refine == key }, set: { if !$0 && refine == key { refine = nil } })) {
            BoardRefinePopover(scene: item, asset: asset(item), storage: document.storage, catalog: catalog, existing: queued(item)) { request in
                edit { $0.enqueue(request) }
            }
        }
    }

    @ViewBuilder func sceneMenu(_ item: StoryboardScene, key: String) -> some View {
        Button("Refine…") { refine = key }
        if item.method == .generate {
            ForEach(["image", "video"], id: \.self) { kind in
                Menu(kind.capitalized + " Model") {
                    Button("Default") { model(item, kind, "") }
                    ForEach(catalog.filter { $0.capability == kind }) { choice in
                        Button(choice.displayName) { model(item, kind, choice.id) }
                    }
                }
            }
        }
        Button("Duplicate") {
            edit { data in
                if let index = data.scenes.firstIndex(where: { $0.id == item.id }) {
                    var copy = item
                    copy.id = UUID()
                    copy.title += " Copy"
                    data.scenes.insert(copy, at: index + 1)
                }
            }
        }
        Button("Split Scene") { split(item) }.disabled(item.frames < 2)
        Button("Remove…", role: .destructive) { removing = item }
    }

    func split(_ item: StoryboardScene) {
        let position = preview.frame - (board.timing.spans.first { $0.id == item.id }?.start ?? 0)
        edit { try $0.split(item.id, at: position > 0 && position < item.frames ? position : item.frames / 2) }
    }

    func model(_ item: StoryboardScene, _ kind: String, _ value: String) {
        if kind == "image" { modify(item.id, .imageModel) { $0.source.imageModel = value } }
        else { modify(item.id, .videoModel) { $0.source.videoModel = value } }
    }
}
