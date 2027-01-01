import CoreGraphics
import Foundation

/// The eight points a layer can be resized from. Corners keep its proportions,
/// edges change one side without restriction.
nonisolated enum BroadcastHandle: CaseIterable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    /// -1 is the left edge, 1 the right one, 0 neither.
    var x: CGFloat {
        switch self {
        case .topLeft, .left, .bottomLeft: -1
        case .top, .bottom: 0
        case .topRight, .right, .bottomRight: 1
        }
    }
    /// -1 is the top edge, 1 the bottom one, 0 neither.
    var y: CGFloat {
        switch self {
        case .topLeft, .top, .topRight: -1
        case .left, .right: 0
        case .bottomLeft, .bottom, .bottomRight: 1
        }
    }
    var isCorner: Bool { x != 0 && y != 0 }
}

/// Layers are stored as fractions of the canvas, whose two axes have different
/// scales. Angles and proportions only make sense in points, so measure there.
nonisolated enum BroadcastPlacement {
    private static let smallest = 0.025
    /// Points within which an edge sticks to the edge of the canvas.
    private static let snap: CGFloat = 6

    /// Layers move freely, even off the canvas. An upright one sticks to the edges
    /// when it gets close, so it can still be lined up exactly.
    static func move(_ frame: CGRect, angle: Double, by translation: CGSize, in canvas: CGSize) -> CGRect {
        guard canvas.width > 0, canvas.height > 0 else { return frame }
        func origin(_ start: CGFloat, _ length: CGFloat, _ distance: CGFloat, _ side: CGFloat) -> CGFloat {
            let moved = start + distance / side
            guard angle == 0, let edge = [0, 1 - length].min(by: { abs($0 - moved) < abs($1 - moved) }),
                  abs(edge - moved) * side <= snap else { return moved }
            return edge
        }
        return BroadcastSource.placed(CGRect(x: origin(frame.minX, frame.width, translation.width, canvas.width),
                                             y: origin(frame.minY, frame.height, translation.height, canvas.height),
                                             width: frame.width, height: frame.height))
    }

    static func centered(_ frame: CGRect) -> CGRect {
        CGRect(x: (1 - frame.width) / 2, y: (1 - frame.height) / 2, width: frame.width, height: frame.height)
    }

    /// The opposite corner or edge stays where it is, even for a rotated layer.
    static func resize(_ frame: CGRect, angle: Double, from handle: BroadcastHandle,
                       by translation: CGSize, in canvas: CGSize) -> CGRect {
        guard canvas.width > 0, canvas.height > 0, frame.width > 0, frame.height > 0 else { return frame }
        let radians = angle * .pi / 180
        let local = CGPoint(x: translation.width, y: translation.height).applying(CGAffineTransform(rotationAngle: -radians))
        let width = frame.width * canvas.width, height = frame.height * canvas.height
        let widest = BroadcastSource.reach * canvas.width, tallest = BroadcastSource.reach * canvas.height
        // The sizes at which the dragged sides of an upright layer meet the edge of the canvas.
        let flushWidth = angle == 0 && handle.x != 0 ? (handle.x > 0 ? 1 - frame.minX : frame.maxX) * canvas.width : nil
        let flushHeight = angle == 0 && handle.y != 0 ? (handle.y > 0 ? 1 - frame.minY : frame.maxY) * canvas.height : nil
        let narrowest = smallest * canvas.width, shortest = smallest * canvas.height
        var w = width + handle.x * local.x, h = height + handle.y * local.y
        if handle.isCorner {
            // Follow the pointer along the diagonal.
            var scale = (w * width + h * height) / (width * width + height * height)
            if let flushWidth, abs(flushWidth - scale * width) <= snap { scale = flushWidth / width }
            else if let flushHeight, abs(flushHeight - scale * height) <= snap { scale = flushHeight / height }
            let limited = max(narrowest / width, shortest / height, min(widest / width, tallest / height, scale))
            w = width * limited
            h = height * limited
        } else {
            if let flushWidth, abs(flushWidth - w) <= snap { w = flushWidth }
            if let flushHeight, abs(flushHeight - h) <= snap { h = flushHeight }
            w = handle.x == 0 ? width : max(narrowest, min(widest, w))
            h = handle.y == 0 ? height : max(shortest, min(tallest, h))
        }
        let shift = CGPoint(x: handle.x * (w - width) / 2, y: handle.y * (h - height) / 2)
            .applying(CGAffineTransform(rotationAngle: radians))
        return BroadcastSource.placed(CGRect(x: frame.midX + (shift.x - w / 2) / canvas.width,
                                             y: frame.midY + (shift.y - h / 2) / canvas.height,
                                             width: w / canvas.width, height: h / canvas.height))
    }

    /// The largest rectangle with the picture's own proportions inside the current one.
    static func fit(_ picture: CGSize, in frame: CGRect, canvas: CGSize) -> CGRect {
        guard picture.width > 0, picture.height > 0 else { return frame }
        let scale = min(frame.width * canvas.width / picture.width, frame.height * canvas.height / picture.height)
        let size = CGSize(width: picture.width * scale / canvas.width, height: picture.height * scale / canvas.height)
        return BroadcastSource.placed(CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2,
                                             width: size.width, height: size.height))
    }

    static func contains(_ point: CGPoint, _ layer: BroadcastSource, in canvas: CGSize) -> Bool {
        let frame = layer.endFrame ?? layer.frame
        let local = CGPoint(x: point.x - frame.midX * canvas.width, y: point.y - frame.midY * canvas.height)
            .applying(CGAffineTransform(rotationAngle: -layer.angle * .pi / 180))
        return abs(local.x) <= frame.width * canvas.width / 2 && abs(local.y) <= frame.height * canvas.height / 2
    }

    /// What a drag moves: the selected layer from anywhere inside it. When it covers the
    /// canvas, something smaller under the pointer goes first, or it could never be reached.
    static func grab(_ point: CGPoint, selected: BroadcastSource?, _ layers: [BroadcastSource], in canvas: CGSize) -> BroadcastSource? {
        let hit = hit(point, layers, in: canvas)
        guard let selected, contains(point, selected, in: canvas) else { return hit }
        let frame = selected.endFrame ?? selected.frame
        guard let hit, frame.contains(BroadcastSource.full) else { return selected }
        let other = hit.endFrame ?? hit.frame
        return other.contains(BroadcastSource.full) ? selected : hit
    }

    /// The smallest layer under the pointer, since full-screen artwork is mostly
    /// transparent and must not cover a camera inset. The frontmost wins a tie.
    static func hit(_ point: CGPoint, _ layers: [BroadcastSource], in canvas: CGSize) -> BroadcastSource? {
        func area(_ layer: BroadcastSource) -> CGFloat {
            let frame = layer.endFrame ?? layer.frame
            return frame.width * frame.height
        }
        return layers.reversed().filter { $0.isVisible && !$0.kind.isAudio && contains(point, $0, in: canvas) }
            .min { area($0) < area($1) }
    }
}
