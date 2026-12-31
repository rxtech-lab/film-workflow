import { ramp } from "./movie/stage";

/** Created on the first click. The audio clock keeps fades smooth even during a fast scroll. */
export class FilmMusic {
  private context = new AudioContext();
  private gain = this.context.createGain();
  private controller = new AbortController();
  private level = 0;
  private timer?: number;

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
    const source = this.context.createBufferSource();
    source.buffer = buffer;
    source.loop = true;
    source.connect(this.gain);
    source.start();
  }

  private fail = () => {
    if (!this.controller.signal.aborted) this.failed();
  };

  /** The film fills the viewport until its sticky stage starts to leave. */
  follow({ top, bottom, height }: Pick<DOMRect, "top" | "bottom" | "height">, viewport: number) {
    const visible = Math.min(bottom, viewport) - Math.max(0, top);
    const level = ramp(visible, 0, Math.max(1, Math.min(height, viewport)));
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
    this.level = 0;
    this.gain.gain.setValueAtTime(0, this.context.currentTime);
    void this.context.suspend().catch(this.fail);
  }

  close() {
    clearTimeout(this.timer);
    this.controller.abort();
    void this.context.close();
  }
}
