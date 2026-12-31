import CoreGraphics
import Foundation
import Observation

@MainActor @Observable
final class BroadcastDesk {
    let document: ProjectDocument
    let outputs = BroadcastOutputs()
    let director: BroadcastDirector
    let speech = BroadcastSpeech()
    private(set) var running = false
    private(set) var issues: [UUID: String] = [:]
    private(set) var programImage: CGImage?
    private(set) var editImage: CGImage?
    private(set) var liveOverlay: BroadcastSource?
    private(set) var loadFailure: String?
    var error: String?
    var preparing: String?
    var progress: Double?
    var show: BroadcastShow {
        didSet {
            if oldValue != show { scheduleSave() }
        }
    }
    var selection: UUID
    var selectedSource: UUID?
    var previewGraphic: UUID?
    private var saveTask: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var engine: BroadcastEngine?
    private var session = UUID()
    private let blank = BroadcastScene(name: "No scene")

    init(document: ProjectDocument, agent: DirectorAgent? = nil) {
        let agent = agent ?? DirectorAgent()
        #if os(iOS)
        director = BroadcastDirector(match: { _, _ in nil }, agent: agent)
        #else
        director = BroadcastDirector(agent: agent)
        #endif
        self.document = document
        let initial: BroadcastShow
        do { initial = try BroadcastShow.load(from: document.storage.packageURL) }
        catch {
            loadFailure = error.localizedDescription
            initial = BroadcastShow()
        }
        show = initial
        selection = initial.lastCut?.id ?? initial.scenes[0].id
    }

    var edited: BroadcastScene {
        show.scenes.first { $0.id == selection } ?? show.scenes[0]
    }

    var currentLayer: BroadcastSource? {
        if let previewGraphic { return show.staged.first { $0.id == previewGraphic } }
        return edited.sources.first { $0.id == selectedSource }
    }

    var program: BroadcastScene {
        var scene = show.lastCut ?? blank
        if let liveOverlay { scene.sources.append(liveOverlay) }
        return scene
    }

    var canStart: Bool {
        running && programImage != nil && show.lastCut != nil && hasPicture(program)
    }

    func hasPicture(_ scene: BroadcastScene) -> Bool {
        scene.sources.contains { $0.isVisible && !$0.kind.isAudio && engine?.isReady($0) == true }
    }

    func ready(_ scene: BroadcastScene) -> Bool {
        running && hasPicture(scene) && !scene.sources.contains { $0.isVisible && engine?.isReady($0) != true }
    }

    var remoteHosts: [String] {
        let scenes = show.scenes + [show.lastCut].compactMap { $0 }
        return Set(scenes.flatMap(\.sources).compactMap { item in
            item.kind == .webRTC ? WHEPEndpoint.url(item.locator)?.host : nil
        }).sorted()
    }

    func start() {
        guard !running, loadFailure == nil else { return }
        session = UUID()
        let id = session
        let feed = outputs.feed, speechInput = speech.input
        let engine = BroadcastEngine(packageURL: document.storage.packageURL, onFrame: { frame in
            feed.submit(frame)
            speechInput.submit(frame.audio)
        }, onPreview: { [weak self] program, edit in
            guard let self, self.session == id else { return }
            self.programImage = program
            self.editImage = edit
        }, onIssues: { [weak self] issues in
            if self?.session == id { self?.issues = issues }
        })
        self.engine = engine
        running = true
        engine.start()
        update()
    }

    func retry() {
        director.manualChange()
        engine?.retry()
    }

    func stop() {
        session = UUID()
        director.pause()
        speech.stop()
        engine?.stop()
        engine = nil
        running = false
        issues = [:]
        programImage = nil
        editImage = nil
        liveOverlay = nil
    }

    func close() async {
        preparation?.cancel()
        stop()
        save()
        await outputs.stopAll()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            self?.save()
        }
    }

    func save() {
        saveTask?.cancel()
        guard loadFailure == nil else { return }
        do {
            try show.save(to: document.storage.packageURL)
            #if os(macOS)
            document.session?.scheduleSave()
            #endif
        }
        catch { self.error = "Couldn’t save the show. \(error.localizedDescription)" }
    }

    func update() {
        guard let engine else { return }
        var preview = edited
        if let previewGraphic, let graphic = show.staged.first(where: { $0.id == previewGraphic }) {
            preview.sources.append(graphic)
        }
        var standby = show.staged
        if director.ticket(.change) != nil {
            standby += show.scenes.filter { $0.id != preview.id }.flatMap(\.sources)
        }
        engine.update(program: program, preview: preview, standby: standby)
    }

    func select(_ id: UUID) {
        director.manualChange()
        selection = id
        selectedSource = nil
        previewGraphic = nil
        update()
    }

    func editScene(_ action: (inout BroadcastScene) -> Void) {
        guard let index = show.scenes.firstIndex(where: { $0.id == selection }) else { return }
        director.manualChange()
        action(&show.scenes[index])
        update()
    }

    func addScene(_ scene: BroadcastScene) {
        show.scenes.append(scene)
        select(scene.id)
    }

    func deleteScene() {
        guard show.scenes.count > 1, selection != show.lastCut?.id else { return }
        show.scenes.removeAll { $0.id == selection }
        select(show.scenes[0].id)
    }

    func chooseLayer(_ id: UUID?, staged: Bool = false) {
        director.manualChange()
        selectedSource = staged ? nil : id
        previewGraphic = staged ? id : nil
        update()
    }

    func setLayer(_ layer: BroadcastSource) {
        director.manualChange()
        if let index = show.staged.firstIndex(where: { $0.id == layer.id }) {
            show.staged[index] = layer
            update()
        } else {
            editScene { scene in
                if let i = scene.sources.firstIndex(where: { $0.id == layer.id }) {
                    scene.sources[i] = layer
                }
            }
        }
    }

    func putSource(_ source: BroadcastSource, replacing id: UUID? = nil, in sceneID: UUID? = nil) {
        // File copies may complete after the operator has changed the preview.
        let target = sceneID ?? selection
        guard let index = show.scenes.firstIndex(where: { $0.id == target }) else { return }
        director.manualChange()
        if let id {
            guard let i = show.scenes[index].sources.firstIndex(where: { $0.id == id }) else { return }
            show.scenes[index].sources[i] = source
        } else { show.scenes[index].sources.append(source) }
        if target == selection { chooseLayer(source.id) }
        else { update() }
    }

    func moveScene(_ delta: Int) {
        guard let i = show.scenes.firstIndex(where: { $0.id == selection }),
              show.scenes.indices.contains(i + delta) else { return }
        director.manualChange()
        show.scenes.swapAt(i, i + delta)
    }

    func moveSource(_ delta: Int) {
        editScene { scene in
            guard let i = scene.sources.firstIndex(where: { $0.id == selectedSource }),
                  scene.sources.indices.contains(i + delta) else { return }
            scene.sources.swapAt(i, i + delta)
        }
    }

    func take() {
        guard ready(edited) else { return }
        director.manualChange()
        show.lastCut = edited
        update()
    }

    func display(_ item: BroadcastSource?) {
        director.manualChange()
        if let item, !canStart || engine?.isReady(item) != true { return }
        liveOverlay = item
        update()
    }

    func stage(_ item: BroadcastSource, select: Bool) {
        var graphic = item
        if graphic.usesCanvasPlacement != true { graphic.frame = show.overlayArea }
        show.staged.append(graphic)
        if select { chooseLayer(graphic.id, staged: true) }
        else { update() }
    }

    #if os(macOS)
    func prepare(name: String, build: @escaping (@escaping @MainActor (RenderProgress) -> Void) async throws -> BroadcastSource,
                 accept: @escaping (BroadcastSource) -> Void) {
        guard preparing == nil else { return }
        director.manualChange()
        preparing = name
        preparation = Task { [weak self] in
            guard let self else { return }
            defer { preparing = nil; progress = nil; preparation = nil }
            do {
                let item = try await build { [weak self] in self?.progress = $0.fraction }
                try Task.checkCancellation()
                accept(item)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func cancelPreparation() { preparation?.cancel() }
    #endif

    func setDirector(_ enabled: Bool, install: Bool = false) {
        if enabled && running {
            director.resume()
            speech.start(language: show.language, install: install) { [weak self] text in self?.hear(text) }
        } else {
            director.pause()
            speech.stop()
        }
        update()
    }

    func hear(_ phrase: String) {
        guard running else { return }
        director.receive(phrase, actions: .init(
            readyScenes: show.scenes.filter(ready),
            create: { [weak self] name in
                guard let self, !show.scenes.contains(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else { return false }
                show.scenes.append(edited.duplicate(named: name))
                update()
                return true
            }, change: { [weak self] id in
                guard let self, let scene = show.scenes.first(where: { $0.id == id }),
                      ready(scene), show.lastCut != scene else { return false }
                show.lastCut = scene
                update()
                return true
            }, generate: { [document, agent = director.agent] name, style in
                #if os(macOS)
                return try await BroadcastGraphics.generate(name, style: style, agent: agent, in: document)
                #else
                return try await BroadcastGraphics.prepare(name, animated: style == .animatedTitle, in: document)
                #endif
            }, stage: { [weak self] item in self?.stage(item, select: false) },
            ready: { [weak self] id in
                guard let self, let item = show.staged.first(where: { $0.id == id }) else { return false }
                return engine?.isReady(item) == true
            },
            display: { [weak self] name, id in
                guard let self, canStart else { return false }
                if name == nil && id == nil {
                    guard liveOverlay != nil else { return false }
                    liveOverlay = nil
                } else {
                    guard var graphic = show.staged.first(where: {
                        $0.id == id || $0.name.localizedCaseInsensitiveCompare(name ?? "") == .orderedSame
                    }), engine?.isReady(graphic) == true else { return false }
                    if graphic.usesCanvasPlacement != true {
                        graphic.frame = show.overlayArea
                        graphic.endFrame = nil
                    }
                    liveOverlay = graphic
                }
                update()
                return true
            },
            graphics: show.staged.map(\.name)
        ))
    }
}
