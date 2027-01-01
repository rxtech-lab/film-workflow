import SwiftUI

/// One strip per sound input, and the level the audience hears. The meters follow the
/// faders, so what they show is what each input adds to the mix.
struct AudioMixer<Actions: View>: View {
    let desk: BroadcastDesk
    var add: () -> Void
    @ViewBuilder var actions: (BroadcastSource) -> Actions

    var body: some View {
        let channels = desk.audioChannels
        HStack(spacing: 0) {
            if channels.isEmpty {
                Button(action: add) {
                    VStack(spacing: 8) {
                        Image(systemName: "mic.badge.plus").font(.system(size: 24, weight: .light))
                        Text("Add a microphone").font(.callout).multilineTextAlignment(.center)
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 2) {
                        ForEach(channels) { channel in
                            AudioStrip(desk: desk, channel: channel)
                                .contextMenu { actions(channel.source) }
                        }
                    }
                    .padding(.horizontal, DeskMetrics.panelInset)
                }
                .scrollIndicators(.never)
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            }
            Divider().padding(.bottom, 10)
            ProgramStrip(levels: desk.levels)
        }
    }
}

private struct AudioStrip: View {
    let desk: BroadcastDesk
    let channel: BroadcastDesk.AudioChannel

    var body: some View {
        let source = channel.source
        let muted = !source.isVisible
        let issue = desk.issues[source.id]
        VStack(spacing: 6) {
            VStack(spacing: 3) {
                Image(systemName: issue == nil ? source.kind.icon : "exclamationmark.triangle.fill")
                    .font(.callout).frame(height: 16)
                    .foregroundStyle(issue == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                Text(source.name).font(.caption).lineLimit(1).truncationMode(.middle)
            }
            .help(issue ?? source.name)
            HStack(spacing: 7) {
                AudioFader(name: source.name, volume: source.volume) { desk.setAudio(source.id, volume: $0) }
                ChannelMeter(levels: desk.levels, input: BroadcastInputKey(source), volume: source.volume, muted: muted)
                    .frame(width: 6)
            }
            .frame(maxHeight: .infinity)
            Text(verbatim: BroadcastGain.label(source.volume))
                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            Button { desk.setAudio(source.id, muted: !muted) } label: {
                Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.caption).frame(width: 34, height: 20)
                    .foregroundStyle(muted ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                    .background(muted ? AnyShapeStyle(.red) : AnyShapeStyle(.primary.opacity(0.08)), in: .rect(cornerRadius: 6))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(muted ? "Unmute" : "Mute")
            .accessibilityLabel(muted ? "Unmute" : "Mute").accessibilityValue(source.name)
            .accessibilityIdentifier("broadcast.audio.mute")
        }
        .frame(width: 62)
        .padding(.top, 2).padding(.bottom, 10)
        .overlay(alignment: .topTrailing) {
            if channel.onProgram {
                Circle().fill(desk.outputs.isActive ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).frame(width: 5, height: 5)
                    .padding(.trailing, 8).padding(.top, 4)
                    .help("The audience hears this input")
            }
        }
        .contentShape(Rectangle())
    }
}

/// Moves with the pointer but never jumps to a click, since the audience would hear it.
private struct AudioFader: View {
    let name: String
    let volume: Double
    let change: (Double) -> Void
    @State private var origin: Double?
    private static let thumb: CGFloat = 13

    var body: some View {
        GeometryReader { proxy in
            let travel = max(1, proxy.size.height - Self.thumb)
            let position = BroadcastGain.position(volume)
            ZStack(alignment: .top) {
                Capsule().fill(.primary.opacity(0.22)).frame(width: 4).frame(maxHeight: .infinity)
                Capsule().fill(.primary.opacity(0.3)).frame(width: 16, height: 1)
                    .offset(y: (1 - BroadcastGain.unity) * travel + Self.thumb / 2)
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color(white: 0.96))
                    .overlay { Capsule().fill(.black.opacity(0.45)).frame(width: 12, height: 1.5) }
                    .frame(width: 24, height: Self.thumb)
                    .shadow(color: .black.opacity(0.35), radius: 1.5, y: 1)
                    .offset(y: (1 - position) * travel)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                let start = origin ?? position
                origin = start
                change(BroadcastGain.volume(start - value.translation.height / travel))
            }.onEnded { _ in origin = nil })
            .simultaneousGesture(TapGesture(count: 2).onEnded { change(1) })
        }
        .frame(width: 26)
        .help("Drag to adjust. Double-click for 0 dB.")
        .accessibilityRepresentation {
            Slider(value: Binding(get: { BroadcastGain.position(volume) }, set: { change(BroadcastGain.volume($0)) }), in: 0...1) {
                Text("Volume")
            }
            .accessibilityValue(Text(verbatim: "\(name), \(BroadcastGain.label(volume))"))
            .accessibilityIdentifier("broadcast.audio.fader")
        }
    }
}

// The meters are the only parts of the mixer that change with every frame.
private struct ChannelMeter: View {
    let levels: BroadcastLevels
    let input: BroadcastInputKey
    let volume: Double
    let muted: Bool

    var body: some View {
        let meter = levels.inputs[input] ?? BroadcastMeter()
        let gain = 20 * log10(max(volume, 0.000_001))
        // While muted, show that the input still picks something up.
        LevelBar(level: meter.level + (muted ? 0 : gain), peak: meter.peak + (muted ? 0 : gain), dimmed: muted)
            .accessibilityHidden(true)
    }
}

private struct ProgramStrip: View {
    let levels: BroadcastLevels
    private static let marks = [0.0, -6, -12, -24, -36, -48]

    var body: some View {
        let peak = max(levels.left.peak, levels.right.peak)
        VStack(spacing: 6) {
            VStack(spacing: 3) {
                Image(systemName: "tv").font(.callout).foregroundStyle(.secondary).frame(height: 16)
                Text("Program").font(.caption).lineLimit(1).minimumScaleFactor(0.8)
            }
            HStack(spacing: 3) {
                LevelBar(level: levels.left.level, peak: levels.left.peak).frame(width: 7)
                LevelBar(level: levels.right.level, peak: levels.right.peak).frame(width: 7)
                GeometryReader { proxy in
                    ForEach(Self.marks, id: \.self) { mark in
                        Text(verbatim: "\(Int(-mark))").font(.system(size: 8).monospacedDigit()).foregroundStyle(.tertiary)
                            .position(x: 7, y: min(proxy.size.height - 4, max(4, (1 - LevelBar.position(mark)) * proxy.size.height)))
                    }
                }
                .frame(width: 14)
            }
            .frame(maxHeight: .infinity)
            Text(verbatim: peak <= BroadcastGain.floor ? "−∞ dB" : "\(peak.formatted(.number.precision(.fractionLength(1)))) dB")
                .font(.caption2.monospacedDigit()).lineLimit(1).fixedSize()
                .foregroundStyle(peak > -0.1 ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            Color.clear.frame(width: 34, height: 20)
                .overlay {
                    if peak > -0.1 {
                        Text("CLIP").font(.caption2.weight(.bold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.red, in: .rect(cornerRadius: 6))
                    }
                }
        }
        .frame(width: 58)
        .padding(.top, 2).padding(.bottom, 10)
        .help("The level your audience hears. Keep speech between −12 and −6 dB.")
        .accessibilityElement()
        .accessibilityLabel("Program level")
        // Coarse steps, so the value isn't announced on every frame.
        .accessibilityValue(Text(verbatim: "\(Int(peak / 6) * 6) dB"))
        .accessibilityIdentifier("broadcast.audio.program")
    }
}

private struct LevelBar: View {
    let level: Double
    let peak: Double
    var dimmed = false

    static func position(_ decibels: Double) -> Double { min(1, max(0, 1 - decibels / BroadcastGain.floor)) }

    var body: some View {
        Canvas { context, size in
            let bounds = CGRect(origin: .zero, size: size)
            context.clip(to: Path(roundedRect: bounds, cornerRadius: min(2, size.width / 2)))
            context.fill(Path(bounds), with: .color(.primary.opacity(0.1)))
            let shading = dimmed ? GraphicsContext.Shading.color(.secondary.opacity(0.5))
                : .linearGradient(Gradient(stops: [
                    .init(color: .green, location: 0), .init(color: .green, location: Self.position(-18)),
                    .init(color: .yellow, location: Self.position(-9)), .init(color: .red, location: Self.position(-2))
                ]), startPoint: CGPoint(x: 0, y: size.height), endPoint: .zero)
            let height = Self.position(level) * size.height
            context.fill(Path(CGRect(x: 0, y: size.height - height, width: size.width, height: height)), with: shading)
            if peak > BroadcastGain.floor {
                let y = (1 - Self.position(peak)) * size.height
                context.fill(Path(CGRect(x: 0, y: min(size.height - 2, y), width: size.width, height: 2)), with: shading)
            }
        }
    }
}
