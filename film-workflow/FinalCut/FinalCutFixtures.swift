import AVFoundation
import Foundation

/// Reproducible sources for the Final Cut Pro installation and round-trip tests.
/// These go through the same compiler, renderer, movie writer and mixer as a user composition.
enum FinalCutFixtures {
    static let width = 1280
    static let height = 720
    static let fps = 30
    static let frames = 120

    static func render(transparent: Bool, revision: Int, to url: URL,
                       progress: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        let project = url.deletingLastPathComponent().appendingPathComponent(".fixture-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: project) }
        try RemotionRuntime.scaffold(at: project, includeComposition: false)
        let source = """
        import { AbsoluteFill, Audio, staticFile, useCurrentFrame } from "remotion";

        export const COMPOSITION_FPS = \(fps);
        export const COMPOSITION_DURATION_IN_FRAMES = \(frames);
        export const COMPOSITION_WIDTH = \(width);
        export const COMPOSITION_HEIGHT = \(height);
        const revision = \(revision);

        \(transparent ? title : syncSlate)
        """
        try source.write(to: project.appendingPathComponent("src/Composition.tsx"), atomically: true, encoding: .utf8)
        if !transparent { try writeSyncTone(to: project.appendingPathComponent("public/sync.wav")) }
        progress(0)
        try await MotionSwiftMovieRenderer.render(.init(
            projectDir: project, output: url, width: width, height: height, fps: fps, preserveAlpha: transparent
        )) { update in
            if let fraction = update.fraction { progress(fraction) }
        }
    }

    /// At 48 kHz one frame is 1600 samples. Each flash starts half a second into
    /// the second and lasts three frames, exactly 100 cycles of a 1 kHz tone.
    private static func writeSyncTone(to url: URL) throws {
        let rate = 48_000
        let count = frames * rate / fps
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let channels = buffer.floatChannelData else {
            throw MotionSwiftEngine.Failure("Could not create the sync tone.")
        }
        buffer.frameLength = AVAudioFrameCount(count)
        for sample in 0..<count {
            let offset = sample % rate - rate / 2
            let value = (0..<rate / 10).contains(offset) ? 0.5 * sin(.pi * 2_000 * Double(offset) / Double(rate)) : 0
            channels[0][sample] = Float(value)
            channels[1][sample] = Float(value)
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        file.close()
    }

    private static let syncSlate = """
    export const MyComposition = () => {
      const frame = useCurrentFrame();
      const flash = frame % 30 >= 15 && frame % 30 < 18;
      return <AbsoluteFill style={{backgroundColor: '#0b1525', color: 'white', fontFamily: 'Helvetica Neue'}}>
        <Audio src={staticFile('sync.wav')} />
        <div style={{position: 'absolute', left: 64, top: 64, width: 64, height: 64,
          backgroundColor: flash ? 'white' : '#0b1525'}} />
        <div style={{position: 'absolute', left: 160, top: 78, fontSize: 28, fontWeight: 600}}>
          SYNC TEST   /   1 kHz   /   v{revision}
        </div>
        <div style={{position: 'absolute', left: 848, top: 72, fontFamily: 'Menlo', fontSize: 44}}>
          {String(frame).padStart(3, '0')} / 120
        </div>
        <div style={{position: 'absolute', left: 64, top: 224, width: 1152, height: 4, backgroundColor: '#34445f'}} />
        {[15, 45, 75, 105].map(i => <div key={i} style={{position: 'absolute', left: 64 + i * 9.6, top: 200,
          width: 28.8, height: 52, backgroundColor: '#516786'}} />)}
        <div style={{position: 'absolute', left: 64 + frame * 9.6, top: 174, width: 9.6, height: 104,
          backgroundColor: flash ? 'white' : '#00dcff'}} />
      </AbsoluteFill>;
    };
    """

    // Swatches centered on (96 + 64 * i, 416) isolate the color conversion
    // from antialiasing and the shadow. Frame 12 is half opacity, 24–95 full.
    private static let title = """
    export const MyComposition = () => {
      const frame = useCurrentFrame();
      const opacity = Math.min(1, frame / 24, (119 - frame) / 24);
      return <AbsoluteFill style={{opacity, color: 'white', fontFamily: 'Helvetica Neue'}}>
        {['#ffffff', 'rgba(255,255,255,0.5)', '#00dcff', 'rgba(0,220,255,0.5)'].map((color, i) =>
          <div key={i} style={{position: 'absolute', left: 72 + 64 * i, top: 392,
            width: 48, height: 48, borderRadius: 24, backgroundColor: color}} />)}
        <div style={{position: 'absolute', left: 328, top: 392, width: 256, height: 48,
          backgroundImage: 'linear-gradient(90deg, white 0%, rgba(255,255,255,0) 100%)'}} />
        <div style={{position: 'absolute', left: 72, top: 488, width: 8, height: 128, backgroundColor: '#00dcff',
          boxShadow: '6px 6px 12px rgba(0,0,0,0.65)'}} />
        <div style={{position: 'absolute', left: 108 + 48 * (1 - opacity), top: 470, fontWeight: 700, fontSize: 80}}>
          Film Studio
        </div>
        <div style={{position: 'absolute', left: 112, top: 580, fontSize: 28, fontWeight: 500}}>
          ALPHA TEST   /   v{revision}
        </div>
      </AbsoluteFill>;
    };
    """
}
