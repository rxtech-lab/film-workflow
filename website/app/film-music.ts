import { acts } from "./movie/cues";
import { ramp } from "./movie/stage";

interface Section {
  /** Where in the film it takes over. */
  from: number;
  /** Seconds into the track. The beats fall 0.05 seconds after each of these times. */
  start: number;
  /** What repeats while the page stays in this part of the film. Loops must not overlap. */
  loop?: readonly [from: number, to: number];
}

/** The score, cut to the film. */
export const sections: readonly Section[] = [
  { from: 0, start: 1.31, loop: [2.31, 8.31] },
  { from: acts.timeline, start: 9.31, loop: [9.31, 17.31] },
  { from: acts.captions, start: 25.31, loop: [27.31, 35.31] },
  { from: acts.rain, start: 17.31, loop: [17.31, 23.31] },
  { from: acts.set, start: 38.31, loop: [39.31, 45.31] },
  { from: acts.live, start: 45.31, loop: [45.31, 51.31] },
  // The last chords ring out.
  { from: acts.finale, start: 56.31 },
];

/** Seconds between beats. Sections change on one, so the pulse never stumbles. */
const beat = 1;
/** Seconds over which the end of a loop blends into its beginning. */
const seam = 0.25;
/** How long the page has to stay in a section before the music changes, in milliseconds. */
const settle = 200;

/** The section for a point in the film. Resting on a boundary keeps the `current` one. */
export function sectionAt(at: number, current?: number) {
  const next = Math.max(0, sections.findLastIndex(({ from }) => at >= from));
  if (current !== undefined && Math.abs(next - current) === 1 && Math.abs(at - sections[Math.max(next, current)].from) < 0.05) return current;
  return next;
}

/** Blends what leads into each loop over its last moments, so that it repeats without a click or a gap. */
export function smoothLoops(samples: Float32Array, rate: number) {
  const length = Math.round(seam * rate);
  const joins = sections.flatMap(({ loop }) => {
    if (!loop) return [];
    const [from, to] = loop.map(time => Math.round(time * rate));
    // Copied first, because one loop can lead straight into another.
    return [{ lead: samples.slice(from - length, from), tail: to - length }];
  });
  for (const { lead, tail } of joins) lead.forEach((sample, i) => {
    const turn = (i + 1) / length * Math.PI / 2;
    samples[tail + i] = samples[tail + i] * Math.cos(turn) + sample * Math.sin(turn);
  });
}

interface Voice {
  section: number;
  source: AudioBufferSourceNode;
  gain: GainNode;
  starts: number;
  ended: boolean;
}

/** Created on the first click. The audio clock keeps fades smooth even during a fast scroll. */
export class FilmMusic {
  private context = new AudioContext();
  private gain = this.context.createGain();
  private controller = new AbortController();
  private level = 0;
  private timer?: number;
  private buffer?: AudioBuffer;
  private voice?: Voice;
  /** The section the page is in. The music follows once the page settles there. */
  private wanted = 0;
  private settling?: number;
  /** When the first beat fell, on the audio clock. */
  private downbeat = 0;

  constructor(private failed: () => void) {
    this.gain.gain.value = 0;
    this.gain.connect(this.context.destination);
    this.load().catch(this.fail);
  }

  private async load() {
    const { signal } = this.controller;
    const response = await fetch("/film/northbound.mp3", { signal });
    if (!response.ok) throw new Error("Could not load the film music.");
    const buffer = await this.context.decodeAudioData(await response.arrayBuffer());
    if (signal.aborted) return;
    for (let i = 0; i < buffer.numberOfChannels; i++) smoothLoops(buffer.getChannelData(i), buffer.sampleRate);
    this.buffer = buffer;
    this.play();
  }

  private fail = () => {
    if (!this.controller.signal.aborted) this.failed();
  };

  /** Moves to the wanted section: on the next beat with a crossfade, or at once if nothing can be heard yet. */
  private play(silent = !this.voice) {
    const { context, buffer, voice: last, wanted } = this;
    if (!buffer || (last?.section === wanted && !(silent && last.ended))) return;
    const { start, loop } = sections[wanted];
    const now = context.currentTime;
    const soon = now + 0.05;
    if (silent) this.downbeat = soon;
    const starts = silent ? soon : this.downbeat + Math.ceil((soon - this.downbeat) / beat) * beat;

    const source = context.createBufferSource(), gain = context.createGain();
    source.buffer = buffer;
    if (loop) {
      source.loop = true;
      [source.loopStart, source.loopEnd] = loop;
    }
    gain.gain.value = silent ? 1 : 0;
    if (!silent) gain.gain.setTargetAtTime(1, starts, 0.15);
    source.connect(gain);
    gain.connect(this.gain);
    const voice: Voice = { section: wanted, source, gain, starts, ended: false };
    this.voice = voice;
    source.onended = () => { voice.ended = true; gain.disconnect(); };
    source.start(starts, start);

    if (!last || last.ended) return;
    // One still waiting for its beat is dropped. The one before it is already fading.
    if (silent || last.starts > now) last.source.stop();
    else {
      last.gain.gain.setTargetAtTime(0, starts, 0.35);
      last.source.stop(starts + 2.5);
    }
  }

  /**
   * Follows the page. The music fades as the sticky stage leaves the viewport, and changes section
   * with `at`, the point in the film. Scrolling back returns to the start of the earlier section.
   */
  follow({ top, bottom, height }: Pick<DOMRect, "top" | "bottom" | "height">, viewport: number, at: number) {
    const visible = Math.min(bottom, viewport) - Math.max(0, top);
    const level = ramp(visible, 0, Math.max(1, Math.min(height, viewport)));
    if (this.level === 0 && level > 0) {
      clearTimeout(this.settling);
      this.wanted = sectionAt(at);
      this.play(true);
    } else if (level > 0) {
      const next = sectionAt(at, this.wanted);
      if (next !== this.wanted) {
        this.wanted = next;
        clearTimeout(this.settling);
        this.settling = window.setTimeout(() => this.play(), settle);
      }
    }
    if (level === this.level) return;
    clearTimeout(this.timer);
    if (this.level === 0) void this.context.resume().catch(this.fail);
    this.level = level;
    this.gain.gain.setTargetAtTime(level, this.context.currentTime, 0.09);
    // Let the tail die away before suspending. A quick reversal cancels this pause.
    if (level === 0) this.timer = window.setTimeout(() => this.pause(), 650);
  }

  pause() {
    clearTimeout(this.timer);
    clearTimeout(this.settling);
    this.level = 0;
    this.gain.gain.setValueAtTime(0, this.context.currentTime);
    void this.context.suspend().catch(this.fail);
  }

  close() {
    clearTimeout(this.timer);
    clearTimeout(this.settling);
    this.controller.abort();
    void this.context.close();
  }
}
