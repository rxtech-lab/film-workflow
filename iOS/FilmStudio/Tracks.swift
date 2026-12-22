import SwiftUI
import VideoEditorCore

struct Tracks: View {
    let session: EditingSession
    let inspect: () -> Void
    @State private var zoom: CGFloat = 1
    @GestureState private var magnification: CGFloat = 1
    private var timeline: Timeline { session.timeline }

    var body: some View {
        GeometryReader { geo in
            let scale = min(160, max(8, (geo.size.width - 32) / max(1, timeline.duration))) * zoom * magnification
            let width = max(geo.size.width - 32, timeline.duration * scale)
            ScrollView([.horizontal, .vertical]) {
                VStack(alignment: .leading, spacing: 6) {
                    ruler(width: width, scale: scale)
                    ForEach(timeline.tracks.filter { !$0.clips.isEmpty }) { track in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                            ForEach(track.clips) { clip in
                                cell(clip, width: max(2, clip.duration * scale - 1))
                                    .offset(x: clip.start * scale)
                            }
                        }.frame(width: width, height: 54).opacity(track.isEnabled ? 1 : 0.5)
                    }
                }
                .overlay(alignment: .leading) {
                    Rectangle().fill(.orange).frame(width: 2)
                        .overlay(alignment: .top) { Circle().fill(.orange).frame(width: 10, height: 10) }
                        .offset(x: session.player.currentTime * scale).allowsHitTesting(false)
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
            }
            .simultaneousGesture(MagnifyGesture().updating($magnification) { value, state, _ in
                state = value.magnification
            }.onEnded { zoom = min(10, max(0.1, zoom * $0.magnification)) })
        }
    }

    private func ruler(width: CGFloat, scale: CGFloat) -> some View {
        Canvas { context, size in
            let step = max(1, ceil(55 / scale))
            for seconds in stride(from: 0.0, through: size.width / scale, by: step) {
                let x = seconds * scale
                context.fill(Path(CGRect(x: x, y: 18, width: 1, height: 8)), with: .foreground)
                context.draw(Text("\(Int(seconds))s").font(.caption2).foregroundStyle(.secondary),
                             at: CGPoint(x: x + 3, y: 8), anchor: .leading)
            }
        }.frame(width: width, height: 28).contentShape(Rectangle())
            .onTapGesture { point in
                session.player.pause()
                session.player.seek(to: min(timeline.duration, point.x / scale))
            }
    }

    private func cell(_ clip: Clip, width: CGFloat) -> some View {
        let color: Color = switch clip.source.kind {
        case .audio: .teal
        case .captions: .purple
        default: .indigo
        }
        return Button {
            if session.selection == clip.id { inspect() } else { session.select(clip.id) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: clip.source.kind.symbol)
                VStack(alignment: .leading) {
                    Text(clip.source.displayName).font(.caption.bold())
                    Text(timeLabel(clip.duration)).font(.caption2)
                }.lineLimit(1)
            }
            .padding(.horizontal, 8).frame(width: width, height: 54, alignment: .leading)
            .foregroundStyle(.white).background(color.gradient)
            .clipShape(.rect(cornerRadius: 8))
            .overlay { if clip.id == session.selection { RoundedRectangle(cornerRadius: 8).strokeBorder(.orange, lineWidth: 3) } }
            .opacity(clip.isEnabled ? 1 : 0.45)
        }.buttonStyle(.plain)
    }
}
