import SwiftUI
import VideoEditorCore
import VideoEditorUI

/// Frames for one preview card while the pointer is over it.
///
/// Sliding the pointer moves through the cut; holding it still plays on from
/// there. Only the newest wanted moment is ever rendered, so a heavy cut drops
/// frames instead of falling behind the pointer.
@MainActor
@Observable
final class PreviewScrubber {
    /// The frame that replaces the thumbnail. Nil when the pointer is elsewhere.
    private(set) var frame: CGImage?
    private(set) var time: TimeInterval?

    static let restBeforePlaying: Duration = .milliseconds(450)
    static let frameInterval: Duration = .milliseconds(80)
    static let size = CGSize(width: 640, height: 640)

    @ObservationIgnored private var loader: Task<Void, Never>?
    @ObservationIgnored private var playback: Task<Void, Never>?
    @ObservationIgnored private var rendered: TimeInterval?

    func move(to fraction: Double, source: LibPreviewSource, duration: TimeInterval, plays: Bool) {
        guard duration > 0, fraction.isFinite else { return }
        let start = min(1, max(0, fraction)) * duration
        show(start, source: source)
        playback?.cancel()
        guard plays else { return }
        playback = Task { [weak self] in
            try? await Task.sleep(for: Self.restBeforePlaying)
            let clock = ContinuousClock()
            let began = clock.now
            while !Task.isCancelled {
                let elapsed = clock.now - began
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                self?.show((start + seconds).truncatingRemainder(dividingBy: duration), source: source)
                try? await Task.sleep(for: Self.frameInterval)
                if self == nil { return }
            }
        }
    }

    func end() {
        playback?.cancel()
        loader?.cancel()
        playback = nil; loader = nil; rendered = nil
        time = nil; frame = nil
    }

    private func show(_ wanted: TimeInterval, source: LibPreviewSource) {
        time = wanted
        guard loader == nil else { return }
        loader = Task { [weak self] in
            while let self, let next = self.time, next != self.rendered, !Task.isCancelled {
                let image = await source.thumbnail(at: next, maximumSize: Self.size)
                guard !Task.isCancelled, self.time != nil else { return }
                self.rendered = next
                if let image { self.frame = image }
            }
            if !Task.isCancelled { self?.loader = nil }
        }
    }
}

/// One choice in a grid: a thumbnail with its length, a name and a detail line.
struct SequencePreviewCard: View {
    let title: String
    var detail: String?
    let source: LibPreviewSource?
    let duration: TimeInterval
    let isSelected: Bool
    let select: () -> Void
    let confirm: () -> Void

    @State private var poster: CGImage?
    @State private var scrubber = PreviewScrubber()
    @State private var width: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 8) {
                picture
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.callout.weight(.medium)).lineLimit(1)
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }
                .padding(.horizontal, 2)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded { select(); confirm() })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text([detail, DurationLabel.short(duration)].compactMap(\.self).joined(separator: ", ")))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .task(id: source) {
            guard let source, duration > 0 else { poster = nil; return }
            poster = await source.thumbnail(at: min(duration * 0.2, 3), maximumSize: PreviewScrubber.size)
        }
        .onDisappear { scrubber.end() }
    }

    private var picture: some View {
        Color.black
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let image = scrubber.frame ?? poster {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                } else {
                    Image(systemName: "film.stack").font(.title2).foregroundStyle(.secondary)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                Text(scrubber.time.map { "\(DurationLabel.short($0)) / \(DurationLabel.short(duration))" } ?? DurationLabel.short(duration))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4))
                    .padding(6)
            }
            .overlay(alignment: .bottomLeading) {
                if let time = scrubber.time, duration > 0 {
                    Rectangle().fill(Color.accentColor).frame(width: width * time / duration, height: 3)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: isSelected ? 3 : 1)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    guard let source, source.canScrub else { return }
                    scrubber.move(to: point.x / width, source: source, duration: duration, plays: !reduceMotion)
                case .ended: scrubber.end()
                }
            }
    }
}

/// The adaptive grid both pickers share.
struct PreviewGrid<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 300), spacing: 18, alignment: .top)], alignment: .leading, spacing: 20) {
                content
            }
            .padding(20)
        }
    }
}
