import SwiftUI

/// Selects, moves, resizes and rotates any picture of the scene directly in Preview.
/// Corners keep the proportions. Edges stretch one side freely.
struct PlacementCanvas: View {
    let desk: BroadcastDesk
    @State private var origin: BroadcastSource?
    private static let space = "broadcast.canvas"
    private static let margin: CGFloat = 11

    private var selected: BroadcastSource? {
        guard let layer = desk.currentLayer, layer.isVisible, !layer.kind.isAudio,
              desk.isPreviewing(layer.id) || desk.edited.sources.contains(where: { $0.id == layer.id }) else { return nil }
        return layer
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack {
                Color.clear.contentShape(Rectangle())
                    .gesture(SpatialTapGesture(coordinateSpace: .named(Self.space)).onEnded { tap in
                        desk.chooseLayer(BroadcastPlacement.hit(tap.location, desk.preview.sources, in: size)?.id)
                    })
                    .simultaneousGesture(move(size))
                    .accessibilityHidden(true)
                if let layer = selected {
                    // A layer can reach far beyond the canvas. Its outline must not cover
                    // the controls around Preview, only leave room for handles on the edge.
                    Color.clear.allowsHitTesting(false)
                        .overlay { outline(layer, size) }
                        .padding(Self.margin)
                        .clipped()
                        .padding(-Self.margin)
                }
            }
        }
        .coordinateSpace(name: Self.space)
    }

    private func outline(_ layer: BroadcastSource, _ canvas: CGSize) -> some View {
        let frame = layer.endFrame ?? layer.frame
        let size = CGSize(width: frame.width * canvas.width, height: frame.height * canvas.height)
        return Rectangle().strokeBorder(Color.accentColor, lineWidth: 1.5)
            .allowsHitTesting(false)
            .overlay {
                ForEach(BroadcastHandle.allCases, id: \.self) { handle in
                    // Edges of a thin layer leave room for its corners.
                    if handle.isCorner || (handle.x == 0 ? size.width : size.height) > 44 {
                        grip(handle)
                            .position(x: (1 + handle.x) / 2 * size.width, y: (1 + handle.y) / 2 * size.height)
                            .gesture(resize(canvas, handle))
                            .allowsHitTesting(isReachable(CGPoint(x: handle.x * size.width / 2, y: handle.y * size.height / 2), layer, canvas))
                    }
                }
            }
            .overlay(alignment: .top) {
                Image(systemName: "arrow.trianglehead.clockwise.rotate.90").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.black)
                    .frame(width: 18, height: 18).background(.white, in: .circle)
                    .shadow(color: .black.opacity(0.4), radius: 1.5, y: 0.5)
                    .contentShape(Circle())
                    .gesture(rotate(canvas)).help("Rotate layer")
                    .offset(y: knob(frame, canvas))
                    .allowsHitTesting(isReachable(CGPoint(x: 0, y: knob(frame, canvas) + 9 - size.height / 2), layer, canvas))
            }
            .frame(width: size.width, height: size.height)
            .rotationEffect(.degrees(layer.angle))
            .position(x: frame.midX * canvas.width, y: frame.midY * canvas.height)
    }

    /// Clipping hides a handle outside Preview but would still let it take clicks there.
    /// A handle that is being dragged keeps working wherever it goes.
    private func isReachable(_ offset: CGPoint, _ layer: BroadcastSource, _ canvas: CGSize) -> Bool {
        let frame = layer.endFrame ?? layer.frame
        let turned = offset.applying(CGAffineTransform(rotationAngle: layer.angle * .pi / 180))
        return origin != nil || CGRect(origin: .zero, size: canvas).insetBy(dx: -Self.margin, dy: -Self.margin)
            .contains(CGPoint(x: frame.midX * canvas.width + turned.x, y: frame.midY * canvas.height + turned.y))
    }

    /// Above the layer, or inside it where the top of the canvas leaves no room.
    private func knob(_ frame: CGRect, _ canvas: CGSize) -> CGFloat {
        let top = frame.minY * canvas.height
        guard top < 30 else { return -28 }
        return max(14, min(14 - top, frame.height * canvas.height - 32))
    }

    private func grip(_ handle: BroadcastHandle) -> some View {
        let shape = RoundedRectangle(cornerRadius: handle.isCorner ? 5 : 3)
        return shape.fill(.white).strokeBorder(Color.accentColor, lineWidth: 1.5)
            .frame(width: handle.isCorner ? 10 : handle.x == 0 ? 20 : 6, height: handle.isCorner ? 10 : handle.x == 0 ? 6 : 20)
            .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
            .padding(6).contentShape(Rectangle())
            .pointerStyle(.frameResize(position: handle.pointer))
            .help(handle.isCorner ? "Resize and keep proportions" : "Resize freely")
    }

    // MARK: - Dragging

    private func drag(_ canvas: CGSize, _ start: @escaping (DragGesture.Value) -> BroadcastSource?,
                      _ change: @escaping (inout CGRect, inout BroadcastSource, DragGesture.Value) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.space))
            .onChanged { value in
                guard canvas.width > 0, canvas.height > 0 else { return }
                if origin == nil {
                    guard let layer = start(value) else { return }
                    origin = layer
                    if desk.selectedSource != layer.id { desk.chooseLayer(layer.id) }
                }
                guard let origin else { return }
                var changed = origin
                var frame = origin.endFrame ?? origin.frame
                change(&frame, &changed, value)
                frame = BroadcastSource.placed(frame)
                if origin.endFrame != nil { changed.endFrame = frame }
                else { changed.frame = frame }
                desk.setLayer(changed)
            }
            .onEnded { _ in origin = nil }
    }

    private func move(_ canvas: CGSize) -> some Gesture {
        drag(canvas, { value in
            BroadcastPlacement.grab(value.startLocation, selected: selected, desk.preview.sources, in: canvas)
        }) { frame, layer, value in
            frame = BroadcastPlacement.move(frame, angle: layer.angle, by: value.translation, in: canvas)
        }
    }

    private func resize(_ canvas: CGSize, _ handle: BroadcastHandle) -> some Gesture {
        drag(canvas, { _ in selected }) { frame, layer, value in
            frame = BroadcastPlacement.resize(frame, angle: layer.angle, from: handle, by: value.translation, in: canvas)
            // A camera is cropped to its new shape. Stretching it would distort faces.
            if !handle.isCorner && layer.kind.isCamera { layer.preserveAspectRatio = true }
        }
    }

    private func rotate(_ canvas: CGSize) -> some Gesture {
        drag(canvas, { _ in selected }) { frame, layer, value in
            let center = CGPoint(x: frame.midX * canvas.width, y: frame.midY * canvas.height)
            func angle(_ point: CGPoint) -> Double { atan2(point.y - center.y, point.x - center.x) }
            layer.angle += (angle(value.location) - angle(value.startLocation)) * 180 / .pi
        }
    }
}

private extension BroadcastHandle {
    var pointer: FrameResizePosition {
        switch self {
        case .topLeft: .topLeading
        case .top: .top
        case .topRight: .topTrailing
        case .right: .trailing
        case .bottomRight: .bottomTrailing
        case .bottom: .bottom
        case .bottomLeft: .bottomLeading
        case .left: .leading
        }
    }
}

/// Size and opacity of whatever is selected, right below the picture it belongs to.
struct SelectionBar: View {
    let desk: BroadcastDesk
    var edit: (BroadcastSource) -> Void

    var body: some View {
        if let layer = desk.currentLayer, !layer.kind.isAudio {
            HStack(spacing: 8) {
                Label(layer.name, systemImage: layer.kind.icon).lineLimit(1).truncationMode(.middle)
                    .layoutPriority(-1)
                Text(verbatim: layer.sizeSummary)
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                Spacer(minLength: 0)
                Image(systemName: "circle.lefthalf.filled").foregroundStyle(.secondary).help("Opacity")
                Slider(value: Binding(get: { layer.layerOpacity }, set: { value in
                    guard var current = desk.currentLayer, current.id == layer.id else { return }
                    current.layerOpacity = value
                    desk.setLayer(current)
                }), in: 0...1)
                .frame(minWidth: 60, maxWidth: 110)
                .accessibilityLabel("Opacity").accessibilityIdentifier("broadcast.graphic.opacity")
                Text(layer.layerOpacity, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit().frame(width: 38, alignment: .trailing)
                button("Original Proportions", "aspectratio") { desk.fitProportions(layer) }
                    .disabled(!desk.running || layer.kind == .group)
                button("Center on Canvas", "dot.scope") {
                    var layer = layer
                    if let end = layer.endFrame { layer.endFrame = BroadcastPlacement.centered(end) }
                    else { layer.frame = BroadcastPlacement.centered(layer.frame) }
                    desk.setLayer(layer)
                }
                .accessibilityIdentifier("broadcast.graphic.center")
                button("Fill Canvas", "arrow.up.left.and.arrow.down.right") {
                    var layer = layer
                    if layer.endFrame != nil { layer.endFrame = BroadcastSource.full }
                    else { layer.frame = BroadcastSource.full }
                    layer.angle = 0
                    desk.setLayer(layer)
                }
                button("Edit Layer", "slider.horizontal.3") { edit(layer) }
                    .accessibilityIdentifier("broadcast.graphic.transform")
            }
        } else if desk.running, !desk.preview.sources.isEmpty {
            Text("Click a picture to move or resize it").foregroundStyle(.secondary)
        }
    }

    private func button(_ title: LocalizedStringKey, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 20, height: 20).contentShape(Rectangle()) }
            .buttonStyle(.borderless).help(title).accessibilityLabel(title)
    }
}
