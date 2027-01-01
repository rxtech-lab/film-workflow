import CoreGraphics
import Foundation
import Observation
import SwiftUI

@MainActor @Observable
final class BroadcastDesk {
    let document: ProjectDocument
    let outputs = BroadcastOutputs()
    let director: BroadcastDirector
    let speech = BroadcastSpeech()
    private(set) var running = false
    private(set) var issues: [UUID: String] = [:]
    /// New on every frame. Only the monitors read them, so nothing else is redrawn that often.
    private(set) var programImage: CGImage?
    private(set) var editImage: CGImage?
    private(set) var hasPictures = false
    /// Moves with the sound. Only the meters read it.
    let levels = BroadcastLevels()
    /// The graphic an agent is writing now, drawn over Preview as its code arrives. It is
    /// not a layer, so Take never publishes it.
    private(set) var sketch: BroadcastSketch? {
        didSet { engine?.sketch = sketch?.picture }
    }
    /// The sources with a picture or sound. Views that ask about readiness follow this.
    private var readySources: Set<String> = []
    /// Graphics over the program, in painter's order.
    private(set) var liveOverlays: [BroadcastSource] = []
    /// Results of the audience apps, polled while the desk is open.
    let audience: LiveAppFeed
    /// A new app, until the operator has seen its link.
    var announced: LiveApp?
    private(set) var loadFailure: String?
    var error: String?
    var preparing: String?
    var show: BroadcastShow {
        didSet {
            if oldValue != show { scheduleSave() }
        }
    }
    var selection: UUID
    var selectedSource: UUID?
    /// Visibility is local to Preview. The project stores the layer order, including hidden layers.
    private var visibleGraphics: Set<UUID> = []
    var previewGraphics: [UUID] { previewedGraphics.map(\.id) }
    private var saveTask: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var engine: BroadcastEngine?
    private var session = UUID()
    private let blank = BroadcastScene(name: "No scene")

    init(document: ProjectDocument, agent: DirectorAgent? = nil, apps: LiveAppAPI? = nil) {
        #if os(macOS)
        audience = LiveAppFeed(api: apps ?? .hosted(.shared))
        #else
        audience = LiveAppFeed(api: apps ?? .hosted(FilmAccount.shared.films))
        #endif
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
        if let settings = initial.director {
            for permission in settings.permissions.compactMap(DirectorPermission.init(rawValue:)) {
                director.set(permission, true)
            }
            #if os(macOS)
            agent.restore(settings)
            #else
            agent.isEnabled = settings.useFoundationModels ?? false
            #endif
        }
        let changed: () -> Void = { [weak self] in self?.saveDirectorSettings() }
        director.settingsChanged = changed
        agent.settingsChanged = changed
        audience.changed = { [weak self] code, data in self?.engine?.setLive(data, for: code) }
    }

    /// Polling belongs to a visible desk. SwiftUI may create a desk it never shows.
    func open() { audience.follow(show.apps ?? []) }

    private func saveDirectorSettings() {
        var settings = show.director ?? .init()
        settings.permissions = DirectorPermission.allCases.filter { director.grants[$0] != nil }.map(\.rawValue)
        #if os(macOS)
        settings.agent = director.agent?.backend?.rawValue ?? "none"
        settings.models = director.agent?.models
        settings.listensOnDevice = director.agent?.listensOnDevice
        #else
        settings.useFoundationModels = director.agent?.isEnabled
        #endif
        show.director = settings
    }

    var edited: BroadcastScene {
        show.scenes.first { $0.id == selection } ?? show.scenes[0]
    }

    var currentLayer: BroadcastSource? {
        guard let selectedSource else { return nil }
        if let layer = show.staged.first(where: { $0.id == selectedSource }) { return layer }
        return edited.sources.first { $0.id == selectedSource }
    }

    var previewedGraphics: [BroadcastSource] {
        show.staged.filter { visibleGraphics.contains($0.id) }
    }

    var preview: BroadcastScene {
        var scene = edited
        scene.sources += previewedGraphics
        return scene
    }

    var canTake: Bool { ready(preview) }

    var program: BroadcastScene {
        var scene = show.lastCut ?? blank
        scene.sources += liveOverlays
        return scene
    }

    var canStart: Bool {
        running && hasPictures && show.lastCut != nil && hasPicture(program)
    }

    func hasPicture(_ scene: BroadcastScene) -> Bool {
        scene.sources.contains { $0.isVisible && !$0.kind.isAudio && isReady($0) }
    }

    func ready(_ scene: BroadcastScene) -> Bool {
        running && hasPicture(scene) && !scene.sources.contains { $0.isVisible && !isReady($0) }
    }

    private func isReady(_ source: BroadcastSource) -> Bool {
        _ = readySources
        return engine?.isReady(source) == true
    }

    private func observeReadiness() {
        let sources = show.staged + (show.scenes + [program]).flatMap(\.sources)
        let ready = Set(sources.filter { engine?.isReady($0) == true }.map { "\($0.id) \($0.revision ?? "")" })
        if ready != readySources { readySources = ready }
        if !hasPictures { hasPictures = true }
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
            self.observeReadiness()
        }, onLevels: { [weak self] peaks, time in
            if self?.session == id { self?.levels.update(peaks, at: time) }
        }, onIssues: { [weak self] issues in
            if self?.session == id { self?.issues = issues }
        })
        self.engine = engine
        engine.sketch = sketch?.picture
        running = true
        audience.interval = 1
        audience.follow(show.apps ?? [])
        for (code, data) in audience.results { engine.setLive(data, for: code) }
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
        hasPictures = false
        readySources = []
        liveOverlays = []
        levels.reset()
        audience.interval = 5
    }

    func close() async {
        preparation?.cancel()
        audience.stop()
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
        let preview = self.preview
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
        visibleGraphics.removeAll()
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

    /// Selecting a hidden layer for editing must not reveal it.
    func chooseLayer(_ id: UUID?, staged: Bool = false) {
        director.manualChange()
        selectedSource = id
        if staged, let id { visibleGraphics.insert(id) }
        update()
    }

    func isPreviewing(_ id: UUID) -> Bool { visibleGraphics.contains(id) }

    func setPreview(_ id: UUID, visible: Bool) {
        guard show.staged.contains(where: { $0.id == id }) else { return }
        director.manualChange()
        selectedSource = id
        if visible { visibleGraphics.insert(id) }
        else { visibleGraphics.remove(id) }
        update()
    }

    func hidePreview(_ id: UUID? = nil) {
        director.manualChange()
        if let id { visibleGraphics.remove(id) }
        else { visibleGraphics.removeAll() }
        update()
    }

    /// Lists put the frontmost layer first. The compositor paints it last.
    func moveGraphics(from offsets: IndexSet, to destination: Int) {
        var layers = Array(show.staged.reversed())
        layers.move(fromOffsets: offsets, toOffset: destination)
        director.manualChange()
        show.staged = Array(layers.reversed())
        update()
    }

    func setLayer(_ layer: BroadcastSource) {
        // Rename and similar edits wait for the next take. The sound itself never does.
        if layer.kind.isAudio { setAudio(layer.id, volume: layer.volume, muted: !layer.isVisible) }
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

    /// Reshapes a layer to the proportions of its own picture, inside the space it has now.
    func fitProportions(_ layer: BroadcastSource) {
        guard let picture = engine?.pictureSize(of: layer) else { return }
        var changed = layer
        let size = CGSize(width: picture.width * layer.crop.width, height: picture.height * layer.crop.height)
        let canvas = CGSize(width: BroadcastFrame.width, height: BroadcastFrame.height)
        let frame = BroadcastPlacement.fit(size, in: layer.endFrame ?? layer.frame, canvas: canvas)
        if layer.endFrame != nil { changed.endFrame = frame }
        else { changed.frame = frame }
        setLayer(changed)
    }

    // MARK: - Sound

    struct AudioChannel: Identifiable, Equatable {
        let source: BroadcastSource
        /// The audience hears this input when it isn't muted.
        let onProgram: Bool
        var id: UUID { source.id }
    }

    /// The inputs of the selected scene, then those only Program still uses.
    var audioChannels: [AudioChannel] {
        let live = show.lastCut?.sources.filter(\.kind.isAudio) ?? []
        let edited = self.edited.sources.filter(\.kind.isAudio)
        return edited.map { source in .init(source: source, onProgram: live.contains { $0.id == source.id }) }
            + live.filter { source in !edited.contains { $0.id == source.id } }.map { .init(source: $0, onProgram: true) }
    }

    /// Unlike pictures, sound is adjusted while the audience listens: a fader works on
    /// Program and on the saved scene at once. It doesn't cancel the director's cues.
    func setAudio(_ id: UUID, volume: Double? = nil, muted: Bool? = nil) {
        func adjust(_ sources: inout [BroadcastSource]) {
            for index in sources.indices where sources[index].id == id && sources[index].kind.isAudio {
                if let volume { sources[index].volume = min(BroadcastGain.maximum, max(0, volume)) }
                if let muted { sources[index].isVisible = !muted }
            }
        }
        var show = self.show
        for index in show.scenes.indices { adjust(&show.scenes[index].sources) }
        if var cut = show.lastCut {
            adjust(&cut.sources)
            show.lastCut = cut
        }
        guard show != self.show else { return }
        self.show = show
        update()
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
            guard let i = scene.sources.firstIndex(where: { $0.id == selectedSource }) else { return }
            // Sound has no place in the stack, and isn't listed with the pictures.
            let audio = scene.sources[i].kind.isAudio
            var next = i + delta
            while scene.sources.indices.contains(next), scene.sources[next].kind.isAudio != audio { next += delta }
            guard scene.sources.indices.contains(next) else { return }
            scene.sources.swapAt(i, next)
        }
    }

    func take() {
        guard canTake else { return }
        director.manualChange()
        // Publish both parts in one engine update without baking graphics into the saved scene.
        show.lastCut = edited
        liveOverlays = previewedGraphics
        update()
    }

    // MARK: - Staged graphics

    /// Grouping and separating only edit Preview. Program keeps its own snapshot.
    func combine(_ ids: Set<UUID>, named name: String) {
        var parts = show.staged.filter { ids.contains($0.id) }
        guard parts.count > 1, let top = show.staged.lastIndex(where: { ids.contains($0.id) }) else { return }
        director.manualChange()
        let index = show.staged[..<top].filter { !ids.contains($0.id) }.count
        // Keep hidden elements out of a visible selection. When combining entirely
        // off-screen artwork, show the newly created group with its elements enabled.
        if !visibleGraphics.isDisjoint(with: ids) {
            for i in parts.indices { parts[i].isVisible = visibleGraphics.contains(parts[i].id) }
        }
        let group = BroadcastSource.group(name, parts)
        show.staged.removeAll { ids.contains($0.id) }
        show.staged.insert(group, at: index)
        visibleGraphics.subtract(ids)
        visibleGraphics.insert(group.id)
        selectedSource = group.id
        update()
    }

    func separate(_ id: UUID) {
        guard let index = show.staged.firstIndex(where: { $0.id == id }), show.staged[index].kind == .group else { return }
        director.manualChange()
        let parts = show.staged[index].parts
        let separated = parts.map { part in
            var layer = part
            layer.isVisible = true
            layer.frame = BroadcastSource.placed(part.frame)
            layer.endFrame = part.endFrame.map(BroadcastSource.placed)
            return layer
        }
        show.staged.replaceSubrange(index...index, with: separated)
        if visibleGraphics.remove(id) != nil { visibleGraphics.formUnion(parts.filter(\.isVisible).map(\.id)) }
        selectedSource = nil
        update()
    }

    /// Makes a graphic part of the selected scene. The staged original stays.
    func addToScene(_ item: BroadcastSource) {
        let copy = item.copy()
        visibleGraphics.remove(item.id)
        putSource(copy)
    }

    func removeGraphic(_ id: UUID) {
        director.manualChange()
        visibleGraphics.remove(id)
        if selectedSource == id { selectedSource = nil }
        show.staged.removeAll { $0.id == id }
        update()
    }

    /// Reads an edited composition back. Everything off air follows the edit. Program
    /// keeps the version it is showing until the next take.
    func reloadGraphic(_ graphic: BroadcastSource) throws {
        try adopt(revision: BroadcastGraphics.sync(graphic, in: document), liveApp: graphic.liveApp, for: graphic.locator)
    }

    private func adopt(revision: String, liveApp: String?, for locator: String) {
        func changed(_ item: BroadcastSource) -> BroadcastSource {
            var item = item
            item.layers = item.layers?.map(changed)
            if item.kind == .motion, item.locator == locator {
                item.revision = revision
                item.liveApp = liveApp
            }
            return item
        }
        show.staged = show.staged.map(changed)
        for index in show.scenes.indices { show.scenes[index].sources = show.scenes[index].sources.map(changed) }
        update()
    }

    // MARK: - Audience apps

    func app(_ code: String?) -> LiveApp? { code.flatMap { code in show.apps?.first { $0.code == code } } }

    var openApps: [LiveApp] { (show.apps ?? []).filter { $0.status == .open } }

    /// Hosts the app, then stages its results and its QR code.
    @discardableResult
    func publish(_ draft: LiveAppDraft) async throws -> [UUID] {
        let app = try await audience.api.create(draft)
        // The link works from here on, so keep the app even if its artwork fails.
        show.apps = (show.apps ?? []) + [app]
        audience.follow(show.apps ?? [])
        if let data = audience.results[app.code] { engine?.setLive(data, for: app.code) }
        announced = app
        let graphics = try await BroadcastGraphics.audience(app, in: document)
        if let index = show.apps?.firstIndex(where: { $0.id == app.id }) {
            show.apps?[index].artwork = .init(results: graphics.results.id, code: graphics.code.id)
        }
        stage(graphics.results, select: false)
        stage(graphics.code, select: false)
        return [graphics.results.id, graphics.code.id]
    }

    func setStatus(_ status: LiveApp.Status, of app: LiveApp) async throws {
        replace(try await audience.api.setStatus(status, of: app))
    }

    func resetAnswers(of app: LiveApp) async throws {
        let app = try await audience.api.reset(app)
        replace(app)
        await audience.refresh(app)
    }

    func deleteApp(_ app: LiveApp) async throws {
        try await audience.api.delete(app)
        show.apps?.removeAll { $0.id == app.id }
        if announced?.id == app.id { announced = nil }
        audience.follow(show.apps ?? [])
    }

    private func replace(_ app: LiveApp) {
        guard let index = show.apps?.firstIndex(where: { $0.id == app.id }) else { return }
        var app = app
        app.artwork = show.apps?[index].artwork
        show.apps?[index] = app
        audience.follow(show.apps ?? [])
    }

    /// The staged graphic with this artwork, or the combined graphic that contains it.
    func staged(_ id: UUID?) -> BroadcastSource? {
        show.staged.first { item in item.nested.contains { $0.id == id } }
    }

    func stage(_ item: BroadcastSource, select: Bool) {
        var graphic = item
        if graphic.usesCanvasPlacement != true { graphic.frame = show.overlayArea }
        show.staged.append(graphic)
        if select { chooseLayer(graphic.id, staged: true) }
        else { update() }
    }

    private(set) var directorProgress: String?
    private(set) var preparationProgress: String?

    func answer(_ text: String) { director.answer(text, actions: directorActions) }

    func retryGraphic(_ id: UUID) {
        guard running else { return }
        director.retryGraphic(id, actions: directorActions)
    }

    /// Runs one piece of the operator's own work beside the desk, with progress and Cancel.
    func prepare<Item>(name: String, build: @escaping (@escaping @MainActor (String) -> Void) async throws -> Item,
                       accept: @escaping (Item) -> Void) {
        guard preparing == nil else { return }
        director.manualChange()
        preparing = name
        preparation = Task { [weak self] in
            guard let self else { return }
            defer { preparing = nil; preparationProgress = nil; preparation = nil }
            do {
                let item = try await build { [weak self] update in
                    self?.preparationProgress = update
                }
                try Task.checkCancellation()
                accept(item)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func cancelPreparation() { preparation?.cancel() }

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
        director.receive(phrase, actions: directorActions)
    }

    private var directorActions: BroadcastDirector.Actions {
        .init(
            readyScenes: show.scenes.filter(ready),
            change: { [weak self] id in
                guard let self, let scene = show.scenes.first(where: { $0.id == id }), ready(scene) else { return false }
                if selection != id { select(id) }
                return true
            }, generate: { [weak self] name, style in
                guard let self else { throw CancellationError() }
                return try await reporting { try await self.draw(name, style: style, progress: $0) }
            }, stage: { [weak self] item in self?.stage(item, select: false) },
            ready: { [weak self] id in
                guard let self, let item = show.staged.first(where: { $0.id == id }) else { return false }
                return engine?.isReady(item) == true
            },
            preview: { [weak self] id in
                guard let self, show.staged.contains(where: { $0.id == id }) else { return false }
                setPreview(id, visible: true)
                return true
            },
            graphics: show.staged.map(\.name),
            showing: previewedGraphics.map(\.name)
        )
    }

    /// Progress of the director's current work, ignored once another one started.
    private func reporting<T>(_ work: (@escaping @MainActor (String) -> Void) async throws -> T) async throws -> T {
        let id = director.renderID
        directorProgress = nil
        defer { if director.renderID == id { directorProgress = nil } }
        return try await work { [weak self] update in
            if self?.director.renderID == id { self?.directorProgress = update }
        }
    }

    func draw(_ name: String, style: BroadcastGraphicStyle,
              progress: @escaping @MainActor (String) -> Void) async throws -> BroadcastSource {
        #if os(macOS)
        let app = openApps.last
        return try await sketching(BroadcastSketch(size: BroadcastGraphics.canvas, live: app?.sample)) { sketch in
            try await BroadcastGraphics.generate(name, style: style, agent: director.agent, app: app, sketch: sketch,
                                                 in: document, progress: progress)
        }
        #else
        try await BroadcastGraphics.prepare(name, animated: style == .animatedTitle, in: document, progress: progress)
        #endif
    }

    /// Shows the graphic in Preview while `work` writes it.
    private func sketching<T>(_ sketch: BroadcastSketch, _ work: (BroadcastSketch) async throws -> T) async throws -> T {
        self.sketch = sketch
        do {
            let result = try await work(sketch)
            sketch.finish()
            replace(sketch)
            return result
        } catch {
            sketch.finish()
            if self.sketch === sketch { self.sketch = nil }
            throw error
        }
    }

    /// Keeps the last draft on screen until the finished graphic can take its place.
    private func replace(_ sketch: BroadcastSketch) {
        func shown() -> [String] { preview.sources.map { "\($0.id) \($0.nested.compactMap(\.revision))" } }
        let before = shown()
        Task { [weak self] in
            for _ in 0..<60 {
                guard let self, self.sketch === sketch, sketch.isVisible else { break }
                if shown() != before, ready(preview) { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if self?.sketch === sketch { self?.sketch = nil }
        }
    }

    /// Changes a staged graphic, or one drawn element inside a combined graphic.
    func redraw(_ name: String, change: String, progress: @escaping @MainActor (String) -> Void) async throws -> UUID {
        #if os(macOS)
        guard let staged = show.staged.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            throw DirectorAgent.Failure(message: String(localized: "“\(name)” isn’t staged."))
        }
        let drawn = staged.nested.filter { $0.kind == .motion }
        guard drawn.count == 1, let graphic = drawn.first else {
            throw DirectorAgent.Failure(message: String(localized: "Name one drawn element to change. “\(name)” can’t be redrawn."))
        }
        let app = app(graphic.liveApp) ?? openApps.last
        // Inside a combined graphic the element has no place of its own on the canvas.
        let placed = staged.parts.first { $0.locator == graphic.locator } ?? graphic
        let project = BroadcastGraphics.project(of: graphic, in: document)
        let size = project.map { CGSize(width: $0.compositionWidth, height: $0.compositionHeight) } ?? BroadcastGraphics.canvas
        let sketch = BroadcastSketch(size: size, replacing: placed, live: app?.sample)
        let changed = try await sketching(sketch) { sketch in
            try await BroadcastGraphics.redraw(graphic, change: change, agent: director.agent, app: app, sketch: sketch,
                                               in: document, progress: progress)
        }
        if let revision = changed.revision { adopt(revision: revision, liveApp: changed.liveApp, for: graphic.locator) }
        return staged.id
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }

    /// A scene around new artwork. It keeps the audio of the current one, so the
    /// presenter is still heard when it goes on air.
    func designScene(_ name: String, brief: String, progress: @escaping @MainActor (String) -> Void) async throws {
        #if os(macOS)
        func taken() -> Bool { show.scenes.contains { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame } }
        guard !taken() else { throw DirectorAgent.Failure(message: String(localized: "A scene named “\(name)” already exists.")) }
        let sound = edited.sources.filter(\.kind.isAudio)
        let request = "A full-screen scene of the show, not an overlay. Cover the whole canvas with a background.\n" + brief
        var artwork = try await draw(name, style: .remotion(brief: request), progress: progress)
        guard !Task.isCancelled, !taken() else {
            BroadcastGraphics.discard(artwork, in: document)
            throw CancellationError()
        }
        artwork.exit = .none
        show.scenes.append(BroadcastScene(name: name, sources: [artwork] + sound.map { $0.copy() }))
        update()
        #else
        throw CocoaError(.featureUnsupported)
        #endif
    }
}
