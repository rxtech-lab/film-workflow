import SwiftUI

extension BlenderNode.Kind {
    var symbol: String {
        switch self {
        case .cube: "cube"
        case .sphere: "circle"
        case .cylinder: "cylinder"
        case .cone: "cone"
        case .plane: "square"
        case .text: "textformat"
        case .camera: "video"
        case .light: "lightbulb"
        case .mesh: "square.3.layers.3d"
        }
    }

    var tint: Color {
        switch self {
        case .camera: .blue
        case .light: .orange
        default: .teal
        }
    }
}

struct BlenderEditorTimeline: View {
    @Bindable var session: BlenderEditorSession
    let sequenceName: String?
    @Binding var skimming: Bool
    let onBack: () -> Void
    let onSave: () -> Void
    let onRender: () -> Void
    @State private var addingObject = false
    @FocusState private var timelineFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            breadcrumb
            Divider()
            controls
            Divider()
            GeometryReader { proxy in
                let labelWidth = min(176, proxy.size.width * 0.28)
                let axis = BlenderFrameAxis(range: session.range, width: max(1, proxy.size.width - labelWidth))
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        Text("Frame").foregroundStyle(.secondary).padding(.leading, 12)
                            .frame(width: labelWidth, alignment: .leading)
                        axis.ruler
                            .contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0).onChanged { session.seek(axis.frame($0.location.x)) })
                    }
                    .font(.caption)
                    .frame(height: 22)
                    Divider()
                    ScrollViewReader { reader in
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(session.design.nodes) { node in
                                    HStack(spacing: 0) {
                                        Button {
                                            session.selection = node.id
                                        } label: {
                                            Label(node.name, systemImage: node.kind.symbol)
                                                .lineLimit(1).padding(.horizontal, 12)
                                                .frame(width: labelWidth, height: 32, alignment: .leading)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .foregroundStyle(session.selection == node.id ? Color.accentColor : .primary)
                                        .accessibilityIdentifier("blender.track.\(node.name)")
                                        BlenderKeyframeLane(session: session, node: node, axis: axis)
                                    }
                                    .frame(height: 32)
                                    .background(session.selection == node.id ? Color.accentColor.opacity(0.10) : .clear)
                                    .id(node.id)
                                }
                            }
                        }
                        .onChange(of: session.selection) { _, id in
                            if let id { reader.scrollTo(id) }
                        }
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard case .active(let point) = phase, skimming, point.x >= labelWidth,
                          NSEvent.pressedMouseButtons == 0 else {
                        session.endSkim()
                        return
                    }
                    session.skim(to: axis.frame(point.x - labelWidth))
                }
                .focusable()
                .focusEffectDisabled()
                .focused($timelineFocused)
                .simultaneousGesture(TapGesture().onEnded { timelineFocused = true })
                .onKeyPress(characters: CharacterSet(charactersIn: "sS")) { press in
                    guard press.modifiers.isDisjoint(with: [.command, .control, .option]) else { return .ignored }
                    skimming.toggle()
                    return .handled
                }
                .overlay(alignment: .topLeading) {
                    BlenderSkimIndicator(session: session, axis: axis)
                        .offset(x: labelWidth)
                        .allowsHitTesting(false)
                    Rectangle().fill(.red)
                        .frame(width: 1.5)
                        .overlay(alignment: .top) {
                            Image(systemName: "arrowtriangle.down.fill").font(.caption).foregroundStyle(.red)
                        }
                        .offset(x: labelWidth + axis.x(session.frame))
                        .allowsHitTesting(false)
                }
            }
        }
        .disabled(session.isSaving)
        .onChange(of: skimming) { _, enabled in
            if !enabled { session.endSkim() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            session.endSkim()
        }
        .onDisappear { session.endSkim() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("blender.timeline")
        .sheet(isPresented: $addingObject) { BlenderObjectSheet(session: session) }
    }

    private var breadcrumb: some View {
        HStack(spacing: 7) {
            Button(action: onBack) {
                Label(sequenceName ?? String(localized: "Library"), systemImage: "chevron.backward").lineLimit(1)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.escape, modifiers: [])
            .accessibilityIdentifier("blender.back")
            Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary)
            Label(session.asset.name, systemImage: "cube").fontWeight(.medium)
            if session.isDirty {
                Circle().fill(.secondary).frame(width: 6, height: 6).help("Unsaved changes")
            }
            Spacer(minLength: 2)
            Group {
                Button("Undo", systemImage: "arrow.uturn.backward") { session.undo() }
                    .keyboardShortcut("z").disabled(!session.canUndo)
                Button("Redo", systemImage: "arrow.uturn.forward") { session.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!session.canRedo)
                Button("Save", action: onSave)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!session.isDirty)
                    .accessibilityIdentifier("blender.save")
                Button("Render", systemImage: "film", action: onRender)
                    .buttonStyle(.borderedProminent)
                    .help("Save changes and render the scene as footage")
                    .accessibilityIdentifier("blender.render")
            }
            .fixedSize()
        }
        .font(.callout).lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background(.bar)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button("Add Object", systemImage: "plus") {
                session.pause()
                addingObject = true
            }
            .accessibilityIdentifier("blender.add-object")
            Divider().padding(.vertical, 5)
            Button("Skim", systemImage: "cursorarrow.motionlines") {
                skimming.toggle()
                timelineFocused = true
            }
            .labelStyle(.iconOnly)
            .tint(skimming ? .accentColor : .secondary)
            .help("Skim (S) previews the frame under the pointer")
            .accessibilityIdentifier("timeline.skim")
            .accessibilityValue(skimming ? "On" : "Off")
            let keys = session.selected?.keyframes.map(\.frame) ?? []
            let previous = keys.filter { $0 < session.frame }.max()
            let next = keys.filter { $0 > session.frame }.min()
            let isKey = keys.contains(session.frame)
            Button("Previous Keyframe", systemImage: "chevron.backward") {
                if let previous { session.seek(previous) }
            }
            .labelStyle(.iconOnly).disabled(previous == nil)
            Button(isKey ? "Remove Keyframe" : "Add Keyframe", systemImage: isKey ? "diamond.fill" : "diamond") {
                session.toggleKeyframe()
            }
            .foregroundStyle(isKey ? Color.orange : .primary)
            .disabled(session.selected == nil)
            .accessibilityIdentifier("blender.keyframe")
            Button("Next Keyframe", systemImage: "chevron.forward") {
                if let next { session.seek(next) }
            }
            .labelStyle(.iconOnly).disabled(next == nil)
            Spacer()
            let scene = session.design.scene
            Text("\(scene.fps.formatted(.number.precision(.fractionLength(0...3)))) fps")
                .foregroundStyle(.secondary)
            TextField("Frame", value: Binding(get: { session.frame }, set: { session.seek($0) }),
                      format: .number.grouping(.never))
                .frame(width: 64).multilineTextAlignment(.trailing)
                .accessibilityIdentifier("blender.frame")
            Text("/ \(scene.last)").foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .monospacedDigit().font(.callout)
        .frame(height: 30)
        .padding(.horizontal, 12)
    }
}

private struct BlenderSkimIndicator: View {
    let session: BlenderEditorSession
    let axis: BlenderFrameAxis

    var body: some View {
        if let frame = session.skimFrame, frame != session.frame {
            Rectangle().fill(.gray.opacity(0.8))
                .frame(width: 1)
                .offset(x: axis.x(frame))
        }
    }
}

private struct BlenderFrameAxis {
    let range: ClosedRange<Int>
    let width: CGFloat
    private var span: Int { max(1, range.upperBound - range.lowerBound) }
    private var extent: CGFloat { max(1, width - 28) }

    func x(_ frame: Int) -> CGFloat {
        14 + CGFloat(frame - range.lowerBound) / CGFloat(span) * extent
    }

    func frame(_ x: CGFloat) -> Int {
        let fraction = min(1, max(0, (x - 14) / extent))
        return min(range.upperBound, range.lowerBound + Int((fraction * CGFloat(span)).rounded()))
    }

    var ruler: some View {
        Canvas { context, size in
            let interval = max(1, CGFloat(span) * 58 / extent)
            let decade = pow(10, floor(log10(interval)))
            let strideSize = Int(([1, 2, 5, 10].first { $0 * decade >= interval } ?? 10) * decade)
            for frame in stride(from: range.lowerBound, through: range.upperBound, by: strideSize) {
                let x = x(frame)
                context.draw(Text(verbatim: String(frame)).font(.caption.monospacedDigit()).foregroundColor(.secondary),
                             at: CGPoint(x: x, y: 9))
                context.fill(Path(CGRect(x: x, y: size.height - 5, width: 1, height: 5)), with: .foreground)
            }
        }
    }
}

private struct BlenderKeyframeLane: View {
    let session: BlenderEditorSession
    let node: BlenderNode
    let axis: BlenderFrameAxis
    @State private var dragged: Int?
    @State private var destination: Int?

    var body: some View {
        let selected = session.selection == node.id
        let color = node.kind.tint
        Canvas { context, size in
            let midY = size.height / 2
            context.fill(Path(CGRect(x: 14, y: midY, width: max(0, size.width - 28), height: 1)),
                         with: .color(color.opacity(0.45)))
            for key in node.keyframes {
                let isDragging = dragged == key.frame
                let frame = isDragging ? (destination ?? key.frame) : key.frame
                let x = axis.x(frame)
                let diamond = Path { path in
                    path.move(to: CGPoint(x: x, y: midY - 6))
                    path.addLine(to: CGPoint(x: x + 6, y: midY))
                    path.addLine(to: CGPoint(x: x, y: midY + 6))
                    path.addLine(to: CGPoint(x: x - 6, y: midY))
                    path.closeSubpath()
                }
                context.fill(diamond, with: .color(isDragging || frame == session.frame ? .orange : .primary))
            }
        }
        .background(color.opacity(selected ? 0.26 : 0.12), in: RoundedRectangle(cornerRadius: 4))
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .help("Click to scrub or drag a diamond to move a keyframe")
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { event in
                session.selection = node.id
                if destination == nil {
                    let start = event.startLocation.x
                    let closest = node.keyframes.min { abs(axis.x($0.frame) - start) < abs(axis.x($1.frame) - start) }
                    if let closest, abs(axis.x(closest.frame) - start) <= 7 { dragged = closest.frame }
                }
                let frame = abs(event.translation.width) < 2 ? dragged ?? axis.frame(event.location.x) : axis.frame(event.location.x)
                destination = frame
                session.seek(frame)
            }
            .onEnded { _ in
                if let dragged, let destination { session.moveKeyframe(node.id, from: dragged, to: destination) }
                dragged = nil
                destination = nil
            }
        )
    }
}
