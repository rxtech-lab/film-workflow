import AppKit
import SceneKit
import SwiftUI
import simd
import VideoEditorCore

struct BlenderEditorViewer: View {
    @Bindable var session: BlenderEditorSession
    @State private var orbit = BlenderOrbit()
    @State private var moveTool = false
    @State private var preview = BlenderCameraPreview()

    var body: some View {
        let scene = session.cameraScene
        let frame = session.cameraFrame
        let rendered = frame.flatMap { request in
            preview.displayed.flatMap { shown in
                shown.frame == request || (session.isPlaying && shown.frame.url == request.url) ? shown.image : nil
            }
        }
        VStack(spacing: 0) {
            HStack {
                Label(session.asset.name, systemImage: "cube").lineLimit(1)
                Spacer(minLength: 6)
                if session.cameraView {
                    ViewThatFits(in: .horizontal) {
                        Text("WASD Move · Q/E Turn · ↑/↓ Aperture · K Keyframe")
                        Text("WASD · Q/E · ↑/↓ · K")
                        Color.clear.frame(width: 0, height: 0)
                    }
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .layoutPriority(-1)
                }
                Picker("View", selection: $session.cameraView) {
                    Text("Orbit").tag(false)
                    Text("Camera").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .disabled(session.camera == nil)
                .accessibilityIdentifier("blender.camera-view")
            }
            .font(.callout)
            .padding(.horizontal, 12).frame(height: 34).background(.bar)
            GeometryReader { proxy in
                let aspect = CGFloat(scene.width) / CGFloat(scene.height)
                let size = proxy.size
                BlenderViewport(session: session, orbit: $orbit, moveTool: moveTool && !session.cameraView)
                    .frame(width: session.cameraView ? min(size.width, size.height * aspect) : size.width,
                           height: session.cameraView ? min(size.height, size.width / aspect) : size.height)
                    .overlay {
                        if let rendered, !session.pickingFocus {
                            Image(decorative: rendered, scale: 1)
                                .resizable().scaledToFit()
                                .background(.black)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.black)
                    .overlay(alignment: .topLeading) {
                        Group {
                            if session.pickingFocus {
                                Text("Click a surface to focus")
                            } else if rendered != nil {
                                Text("Rendered Preview")
                            } else if session.design.nodes.contains(where: { $0.kind == .mesh && $0.preview == nil }) {
                                Text("Proxy Preview")
                            } else {
                                Text("Draft Preview")
                            }
                        }
                            .font(.caption.weight(.medium)).foregroundStyle(.white)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(session.pickingFocus ? Color.accentColor : .black.opacity(0.5), in: Capsule())
                            .padding(10).allowsHitTesting(false)
                    }
                    .accessibilityIdentifier("blender.viewport")
            }
            transport
        }
        .disabled(session.isSaving)
        .onChange(of: frame, initial: true) { _, frame in preview.show(frame) }
        .onDisappear { preview.show(nil); session.pause() }
    }

    private var transport: some View {
        HStack(spacing: 9) {
            Button("Previous Frame", systemImage: "backward.frame.fill") { session.seek(session.frame - 1) }
            Button(session.isPlaying ? "Pause" : "Play", systemImage: session.isPlaying ? "pause.fill" : "play.fill") {
                session.togglePlayback()
            }
            .keyboardShortcut(.space, modifiers: [])
            .accessibilityIdentifier("blender.play")
            Button("Next Frame", systemImage: "forward.frame.fill") { session.seek(session.frame + 1) }
            ViewThatFits(in: .horizontal) {
                Text("Frame \(session.previewFrame)")
                Text(verbatim: String(session.previewFrame))
            }
            .font(.callout.monospacedDigit()).lineLimit(1)
            Spacer(minLength: 0)
            if session.cameraView, let camera = session.camera {
                BlenderCameraControls(session: session, pose: camera.pose(at: session.previewFrame))
                    .layoutPriority(-1)
                Divider().frame(height: 16)
                Button("Select Camera", systemImage: "video") { session.selection = session.camera?.id }
                    .help("Select the active camera in the inspector")
            } else {
                Toggle("Move Object", systemImage: "arrow.up.and.down.and.arrow.left.and.right", isOn: $moveTool)
                    .toggleStyle(.button)
                    .help("Drag an object in the plane of the screen")
                    .accessibilityIdentifier("blender.move")
                Button("Align Camera to View", systemImage: "camera.viewfinder") {
                    guard let camera = session.camera else { return }
                    session.updatePose(camera.id) {
                        $0.location = orbit.pose.location
                        $0.rotation = orbit.pose.rotation
                    }
                    session.selection = camera.id
                    session.cameraView = true
                }
                .disabled(session.camera == nil || session.camera?.parentID != nil)
                .help("Set the active camera’s position and rotation from this view")
                Button("Reset View", systemImage: "arrow.counterclockwise") { orbit = BlenderOrbit() }
                    .help("Reset orbit and zoom")
            }
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless)
        .padding(.horizontal, 12).frame(height: 38).background(.bar)
    }
}

/// Blender's cameras point down local −Z, with +Y up. Restrict the orbit to
/// zero roll so it can also be applied directly to the Blender camera.
nonisolated private struct BlenderOrbit {
    var yaw = 36.87
    var pitch = 63.435
    var distance = 7.5
    var target = BlenderVector()

    var pose: BlenderPose {
        let a = yaw * .pi / 180
        let b = pitch * .pi / 180
        let location = BlenderVector(x: target.x + distance * sin(a) * sin(b),
                                     y: target.y - distance * cos(a) * sin(b),
                                     z: target.z + distance * cos(b))
        return BlenderPose(location: location, rotation: .init(x: pitch, z: yaw))
    }
}

private struct BlenderViewport: NSViewRepresentable {
    let session: BlenderEditorSession
    @Binding var orbit: BlenderOrbit
    let moveTool: Bool

    func makeNSView(context: Context) -> BlenderStage {
        let stage = BlenderStage()
        stage.prepare()
        return stage
    }

    func updateNSView(_ stage: BlenderStage, context: Context) {
        stage.onSelect = { session.selection = $0 }
        stage.pickingFocus = session.pickingFocus
        stage.onPickFocus = { session.setFocusDistance($0) }
        stage.onOrbit = { orbit = $0 }
        stage.moveTool = moveTool
        stage.onMove = { id, position in
            session.updatePose(id) { $0.location = position }
        }
        stage.onBeginMove = { session.pause() }
        stage.apply(session, orbit: orbit)
    }
}

private extension BlenderVector {
    nonisolated var vector: SIMD3<Float> { SIMD3(Float(x), Float(y), Float(z)) }
}

private extension SCNNode {
    nonisolated func apply(_ pose: BlenderPose) {
        simdPosition = pose.location.vector
        simdOrientation = simd_quatf(vector: SIMD4<Float>(pose.orientation.vector))
        simdScale = pose.scale.vector
    }
}

private final class BlenderStage: SCNView {
    var onSelect: ((UUID) -> Void)?
    var pickingFocus = false {
        didSet { if pickingFocus && !oldValue { window?.makeFirstResponder(self) } }
    }
    var onPickFocus: ((Double) -> Void)?
    var onOrbit: ((BlenderOrbit) -> Void)?
    var onMove: ((UUID, BlenderVector) -> Void)?
    var onBeginMove: (() -> Void)?
    var moveTool = false
    private var move: (id: UUID, start: CGPoint, origin: SCNVector3)?
    private var orbit = BlenderOrbit()
    private let observer = SCNNode()
    private let grid = SCNNode()
    private let graph = BlenderSceneGraph()
    private var mouseMoved = false
    private weak var cameraSession: BlenderEditorSession?
    private var heldKeys: [UInt16: BlenderCameraKey] = [:]
    private var movement: Task<Void, Never>?
    private var lastDragPoint: CGPoint?
    private var cameraGesture = UUID()
    private var lastZoom = -Double.infinity

    override var acceptsFirstResponder: Bool { cameraSession != nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopCameraInput()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        center.addObserver(self, selector: #selector(endWindowCameraInput(_:)),
                           name: NSWindow.didResignKeyNotification, object: window)
        if acceptsFirstResponder { window.makeFirstResponder(self) }
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        stopCameraInput()
        return true
    }

    @objc private func endWindowCameraInput(_ notification: Notification) {
        stopCameraInput()
    }

    private func stopCameraInput() {
        heldKeys.removeAll()
        movement?.cancel()
        movement = nil
        lastDragPoint = nil
        lastZoom = -.infinity
    }

    override func keyDown(with event: NSEvent) {
        guard let cameraSession, !cameraSession.isSaving, window?.firstResponder === self,
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else {
            super.keyDown(with: event)
            return
        }
        if event.specialKey == .upArrow || event.specialKey == .downArrow {
            cameraSession.adjustAperture(by: event.specialKey == .upArrow ? 1 : -1)
            return
        }
        let text = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if text == "\u{1B}", cameraSession.pickingFocus {
            cameraSession.pickingFocus = false
            return
        }
        guard let key = BlenderCameraKey(rawValue: text == "+" ? "=" : text) else {
            super.keyDown(with: event)
            return
        }
        guard !event.isARepeat else { return }
        if key == .keyframe {
            cameraSession.toggleCameraKeyframe()
            return
        }

        // Track physical keys for release even if Shift or the keyboard layout changes.
        heldKeys[event.keyCode] = key
        guard movement == nil else { return }
        // A drag or wheel event while flying belongs to the same undo step.
        if lastDragPoint == nil { cameraGesture = UUID() }
        lastZoom = -.infinity
        cameraSession.moveCamera([key], duration: 1.0 / 60, gesture: cameraGesture)
        movement = Task { [weak self] in
            var last = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard !Task.isCancelled else { return }
                guard let self, let session = self.cameraSession, self.window?.firstResponder === self,
                      session.cameraView, !session.isSaving else {
                    self?.stopCameraInput()
                    return
                }
                // Bound the step after a stalled frame so the camera cannot jump.
                let now = ProcessInfo.processInfo.systemUptime
                session.moveCamera(Set(self.heldKeys.values), duration: min(now - last, 0.05), gesture: self.cameraGesture)
                last = now
            }
        }
    }

    override func keyUp(with event: NSEvent) {
        guard heldKeys.removeValue(forKey: event.keyCode) != nil else {
            super.keyUp(with: event)
            return
        }
        if heldKeys.isEmpty {
            movement?.cancel()
            movement = nil
        }
    }

    func prepare() {
        antialiasingMode = .multisampling4X
        let scene = graph.scene
        self.scene = scene
        observer.camera = SCNCamera()
        scene.rootNode.addChildNode(observer)
        grid.position.z = -1
        scene.rootNode.addChildNode(grid)
        for index in -12...12 {
            let i = CGFloat(index)
            let x = SCNNode(geometry: SCNBox(width: 24, height: 0.012, length: 0.012, chamferRadius: 0))
            x.position = SCNVector3(0, i, 0)
            let y = SCNNode(geometry: SCNBox(width: 0.012, height: 24, length: 0.012, chamferRadius: 0))
            y.position = SCNVector3(i, 0, 0)
            for line in [x, y] {
                line.geometry?.firstMaterial?.lightingModel = .constant
                line.geometry?.firstMaterial?.diffuse.contents = index == 0
                    ? (line === x ? NSColor.systemRed : .systemGreen) : NSColor(white: 0.28, alpha: 1)
                grid.addChildNode(line)
            }
        }
    }

    func apply(_ session: BlenderEditorSession, orbit: BlenderOrbit) {
        SCNTransaction.begin()
        SCNTransaction.disableActions = true
        defer { SCNTransaction.commit() }
        self.orbit = orbit
        // Request focus when entering Camera, never on subsequent pose or
        // frame updates while the timeline or an inspector field has focus.
        let active = session.cameraView && session.camera != nil ? session : nil
        if cameraSession !== active {
            stopCameraInput()
            cameraSession = active
            if active != nil {
                window?.makeFirstResponder(self)
            } else if window?.firstResponder === self {
                window?.makeFirstResponder(nil)
            }
        }
        toolTip = session.cameraView
            ? pickingFocus
                ? String(localized: "Click a surface to focus the camera at that depth.")
                : String(localized: "Drag to look, Shift-drag to pan, scroll or pinch to zoom. Click to use WASD to move, Q/E to turn, +/− to zoom, ↑/↓ for aperture, and K for a keyframe.")
            : moveTool
            ? String(localized: "Drag an object to move it. Use the inspector for exact coordinates.")
            : String(localized: "Click to select. Drag to orbit, Shift-drag to pan, scroll to zoom.")
        observer.apply(orbit.pose)
        var design = session.design
        design.scene = session.cameraScene
        graph.apply(design, frame: session.previewFrame, cameraView: session.cameraView,
                    selection: session.selection, moving: move?.id)
        grid.isHidden = session.cameraView
        if session.cameraView, let id = session.camera?.id {
            pointOfView = graph.nodes[id]
        } else {
            pointOfView = observer
        }
    }

    private func object(at point: CGPoint) -> UUID? {
        hitTest(point, options: nil).compactMap { $0.node.name.flatMap(UUID.init) }.first
    }

    override func mouseDown(with event: NSEvent) {
        if acceptsFirstResponder { window?.makeFirstResponder(self) }
        mouseMoved = false
        move = nil
        if cameraSession != nil {
            if movement == nil { cameraGesture = UUID() }
            lastZoom = -.infinity
            lastDragPoint = event.locationInWindow
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard moveTool, let id = object(at: point), let node = graph.nodes[id] else { return }
        onBeginMove?()
        onSelect?(id)
        move = (id, point, projectPoint(node.worldPosition))
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            move = nil
            lastDragPoint = nil
        }
        let point = convert(event.locationInWindow, from: nil)
        if !mouseMoved, cameraSession != nil, pickingFocus {
            guard let camera = pointOfView, let hit = hitTest(point, options: nil).first else { return }
            // Depth of field uses the distance to the focal plane, even for off-axis hits.
            let world = hit.worldCoordinates
            let offset = SIMD3<Float>(Float(world.x), Float(world.y), Float(world.z)) - camera.simdWorldPosition
            let depth = simd_dot(offset, simd_normalize(camera.simdWorldFront))
            if depth.isFinite, depth > 0 { onPickFocus?(Double(depth)) }
        } else if !mouseMoved, let id = object(at: point) {
            onSelect?(id)
        } else if let move, let node = graph.nodes[move.id] {
            let p = node.position
            onMove?(move.id, BlenderVector(x: p.x, y: p.y, z: p.z))
        }
    }

    override func mouseDragged(with event: NSEvent) {
        mouseMoved = true
        if let cameraSession, let previous = lastDragPoint {
            let point = event.locationInWindow
            lastDragPoint = point
            let size = max(1, bounds.width, bounds.height)
            let dx = Double((point.x - previous.x) / size)
            let dy = Double((point.y - previous.y) / size)
            cameraSession.editCamera(gesture: cameraGesture) { pose in
                if event.modifierFlags.contains(.shift) {
                    // Keep the plane in focus under the pointer at any focal length.
                    let depth = max(0.01, pose.focusDistance ?? BlenderPose.defaultFocusDistance)
                    let span = pose.orthoScale ?? (36 * depth / pose.lens)
                    pose.translateCamera(by: [-dx * span, -dy * span, 0])
                } else {
                    let angle = pose.orthoScale == nil ? 2 * atan(18 / pose.lens) * 180 / .pi : 90
                    pose.rotation.z -= dx * angle
                    pose.rotation.x += dy * angle
                }
            }
            return
        }
        guard pointOfView === observer else { return }
        if let move, let node = graph.nodes[move.id], let parent = node.parent {
            // Keep the original depth and cursor offset. Preview directly on
            // the node so the entire drag commits as a single pose edit.
            let point = convert(event.locationInWindow, from: nil)
            let world = unprojectPoint(SCNVector3(move.origin.x + point.x - move.start.x,
                                                 move.origin.y + point.y - move.start.y, move.origin.z))
            let local = parent.convertPosition(world, from: nil)
            guard [local.x, local.y, local.z].allSatisfy({ abs($0) <= 1_000_000 }) else { return }
            node.position = local
            return
        } else if event.modifierFlags.contains(.shift) {
            let motion = SIMD3<Float>(Float(-event.deltaX), Float(event.deltaY), 0) * Float(orbit.distance * 0.002)
            let delta = observer.simdOrientation.act(motion)
            orbit.target.x += Double(delta.x)
            orbit.target.y += Double(delta.y)
            orbit.target.z += Double(delta.z)
        } else {
            orbit.yaw -= event.deltaX * 0.5
            orbit.pitch = min(179, max(1, orbit.pitch - event.deltaY * 0.5))
        }
        onOrbit?(orbit)
    }

    override func scrollWheel(with event: NSEvent) {
        if cameraSession != nil {
            let rate = event.hasPreciseScrollingDeltas ? 0.005 : 0.08
            zoomCamera(by: Double(event.scrollingDeltaY) * rate, event: event)
            return
        }
        guard pointOfView === observer else { return }
        orbit.distance = min(10_000, max(0.1, orbit.distance * exp(-event.scrollingDeltaY * 0.025)))
        onOrbit?(orbit)
    }

    override func magnify(with event: NSEvent) {
        guard cameraSession != nil else { super.magnify(with: event); return }
        zoomCamera(by: Double(event.magnification), event: event)
    }

    private func zoomCamera(by amount: Double, event: NSEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        // Wheels without gesture phases send a burst of independent scroll events.
        if movement == nil, lastDragPoint == nil, event.phase == .began || now - lastZoom > 0.3 {
            cameraGesture = UUID()
        }
        lastZoom = now
        guard amount != 0 else { return }
        cameraSession?.editCamera(gesture: cameraGesture) { $0.zoomCamera(by: amount) }
    }
}

/// The interactive viewport and the offscreen preview renderer each own a graph.
/// Keep geometry, lighting, hierarchy and keyframe interpolation identical in both.
nonisolated final class BlenderSceneGraph {
    let scene = SCNScene()
    private let objects = SCNNode()
    private(set) var nodes: [UUID: SCNNode] = [:]
    private var textBodies: [UUID: String] = [:]

    init() {
        scene.background.contents = NSColor(srgbRed: 0.115, green: 0.13, blue: 0.155, alpha: 1)
        scene.rootNode.addChildNode(objects)
        let ambient = SCNNode()
        ambient.light = SCNLight()
        ambient.light?.type = .ambient
        ambient.light?.intensity = 380
        scene.rootNode.addChildNode(ambient)
    }

    func previewCamera(for design: BlenderDesign) -> SCNNode {
        if let camera = design.nodes.first(where: { $0.kind == .camera }), let node = nodes[camera.id] {
            return node
        }
        let observer = SCNNode()
        observer.camera = SCNCamera()
        observer.apply(BlenderOrbit().pose)
        scene.rootNode.addChildNode(observer)
        return observer
    }

    func apply(_ design: BlenderDesign, frame: Int, cameraView: Bool,
               selection: UUID? = nil, moving: UUID? = nil) {
        if nodes.keys.count != design.nodes.count || design.nodes.contains(where: { nodes[$0.id] == nil })
            || design.nodes.contains(where: { $0.kind == .text && textBodies[$0.id] != $0.text }) {
            rebuild(design.nodes)
        }
        for item in design.nodes {
            guard let node = nodes[item.id], let visual = node.childNodes.first else { continue }
            let pose = item.pose(at: frame)
            if moving != item.id { node.apply(pose) }
            let color = NSColor(hex: item.color) ?? .white
            if let camera = node.camera {
                camera.projectionDirection = design.scene.width >= design.scene.height ? .horizontal : .vertical
                camera.usesOrthographicProjection = pose.orthoScale != nil
                if let span = pose.orthoScale {
                    // SceneKit measures from the center to the edge. Blender uses the full span.
                    camera.orthographicScale = span / 2
                } else {
                    camera.sensorHeight = 36
                    camera.focalLength = pose.lens
                }
                camera.wantsDepthOfField = pose.usesDepthOfField
                camera.fStop = pose.aperture ?? BlenderPose.defaultAperture
                camera.focusDistance = pose.focusDistance ?? BlenderPose.defaultFocusDistance
                camera.motionBlurIntensity = min(1, (design.shutterSpeed ?? 0) * design.scene.fps)
            }
            node.light?.intensity = pose.energy
            node.light?.color = color
            visual.isHidden = cameraView && (node.light != nil || node.camera != nil)
            let material = visual.geometry?.firstMaterial
            material?.diffuse.contents = item.kind == .camera ? NSColor.systemBlue : color
            material?.emission.contents = !cameraView && item.id == selection
                ? NSColor(srgbRed: 0.15, green: 0.08, blue: 0, alpha: 1) : NSColor.black
            visual.childNodes.first?.isHidden = cameraView || item.id != selection
        }
    }

    private func rebuild(_ items: [BlenderNode]) {
        objects.childNodes.forEach { $0.removeFromParentNode() }
        textBodies.removeAll(keepingCapacity: true)
        nodes = Dictionary(uniqueKeysWithValues: items.map { ($0.id, makeNode($0)) })
        for item in items {
            guard let node = nodes[item.id] else { continue }
            if let parentID = item.parentID, let parent = nodes[parentID] {
                let offset = SCNNode()
                if let a = item.parentInverse, a.count == 16 {
                    func column(_ i: Int) -> SIMD4<Float> { SIMD4(a[i..<i + 4].map(Float.init)) }
                    offset.simdTransform = simd_float4x4(column(0), column(4), column(8), column(12))
                }
                parent.addChildNode(offset)
                offset.addChildNode(node)
            } else {
                objects.addChildNode(node)
            }
        }
    }

    private func makeNode(_ item: BlenderNode) -> SCNNode {
        let node = SCNNode()
        let geometry: SCNGeometry
        switch item.kind {
        case .cube: geometry = SCNBox(width: 2, height: 2, length: 2, chamferRadius: 0)
        case .sphere: geometry = SCNSphere(radius: 1)
        case .cylinder: geometry = SCNCylinder(radius: 1, height: 2)
        case .cone: geometry = SCNCone(topRadius: 0, bottomRadius: 1, height: 2)
        case .plane: geometry = SCNPlane(width: 2, height: 2)
        case .text:
            textBodies[item.id] = item.text
            if item.previewText == item.text, let glyphs = mesh(item.preview) {
                geometry = glyphs
                break
            }
            // Blender text of size 1 spans one unit per em. Build at 10 pt for smooth outlines, then scale.
            let text = SCNText(string: item.text ?? "", extrusionDepth: 1)
            text.font = NSFont.systemFont(ofSize: 10, weight: .semibold)
            text.flatness = 0.1
            text.alignmentMode = CATextLayerAlignmentMode.center.rawValue
            geometry = text
        case .camera:
            node.camera = SCNCamera()
            geometry = SCNBox(width: 0.55, height: 0.36, length: 0.3, chamferRadius: 0.04)
        case .light:
            node.light = SCNLight()
            node.light?.type = .omni
            geometry = SCNSphere(radius: 0.14)
        case .mesh:
            let d = item.dimensions ?? .init(x: 1, y: 1, z: 1)
            geometry = mesh(item.preview) ?? SCNBox(width: max(d.x, 0.01), height: max(d.y, 0.01),
                                                    length: max(d.z, 0.01), chamferRadius: 0)
        }
        let visual = SCNNode(geometry: geometry)
        visual.name = item.id.uuidString
        visual.simdPosition = item.center?.vector ?? .zero
        if item.kind == .cylinder || item.kind == .cone { visual.eulerAngles.x = .pi / 2 }
        if geometry is SCNText {
            // Fit edits and translations to the imported sign until Blender supplies new glyphs.
            let (low, high) = geometry.boundingBox
            visual.pivot = SCNMatrix4MakeTranslation((low.x + high.x) / 2, (low.y + high.y) / 2, (low.z + high.z) / 2)
            if let size = item.dimensions, size.x > 0, size.y > 0, high.x > low.x, high.y > low.y {
                let scale = min(size.x / (high.x - low.x), size.y / (high.y - low.y))
                visual.scale = SCNVector3(scale, scale, max(size.z, 0.001))
            } else {
                visual.scale = SCNVector3(0.1, 0.1, 0.1)
            }
        }
        let material = SCNMaterial()
        material.lightingModel = [.light, .camera].contains(item.kind) ? .constant : .blinn
        material.isDoubleSided = true
        geometry.materials = [material]
        visual.addChildNode(outline(for: geometry))
        node.addChildNode(visual)
        return node
    }

    /// Blender exports bounded, interleaved float32 position + normal triples.
    private func mesh(_ data: Data?) -> SCNGeometry? {
        guard let data, !data.isEmpty, data.count.isMultiple(of: 72) else { return nil }
        func source(_ semantic: SCNGeometrySource.Semantic, offset: Int) -> SCNGeometrySource {
            SCNGeometrySource(data: data, semantic: semantic, vectorCount: data.count / 24, usesFloatComponents: true,
                              componentsPerVector: 3, bytesPerComponent: 4, dataOffset: offset, dataStride: 24)
        }
        let triangles = SCNGeometryElement(data: nil, primitiveType: .triangles,
                                           primitiveCount: data.count / 72, bytesPerIndex: 4)
        return SCNGeometry(sources: [source(.vertex, offset: 0), source(.normal, offset: 12)], elements: [triangles])
    }

    private func outline(for geometry: SCNGeometry) -> SCNNode {
        let box = geometry.boundingBox
        let corners = (0..<8).map { index in
            SCNVector3(index & 1 == 0 ? box.min.x - 0.01 : box.max.x + 0.01,
                       index & 2 == 0 ? box.min.y - 0.01 : box.max.y + 0.01,
                       index & 4 == 0 ? box.min.z - 0.01 : box.max.z + 0.01)
        }
        let edges: [Int32] = [0, 1, 1, 3, 3, 2, 2, 0, 4, 5, 5, 7, 7, 6, 6, 4, 0, 4, 1, 5, 2, 6, 3, 7]
        let outline = SCNGeometry(sources: [SCNGeometrySource(vertices: corners)],
                                  elements: [SCNGeometryElement(indices: edges, primitiveType: .line)])
        let wire = SCNMaterial()
        wire.lightingModel = .constant
        wire.diffuse.contents = NSColor.systemOrange
        outline.materials = [wire]
        return SCNNode(geometry: outline)
    }
}
