import type { Shot } from "./cues";
import marks from "./marks.json";

export type Spots = Record<string, readonly (readonly [number, number])[]>;
const prints = marks as unknown as Record<string, { sizes: number[]; marks: Spots } | undefined>;

const name = (shot: Shot, tall: boolean) => tall ? `${shot}-tall` : shot;
export const frameCount = (shot: Shot, tall: boolean) => prints[name(shot, tall)]?.sizes.length ?? 0;
/** Where a named thing is in a frame, as a fraction of the picture from its top left. */
export const spotAt = (shot: Shot, tall: boolean, spot: string, frame: number) => prints[name(shot, tall)]?.marks[spot]?.[frame];

/** One shot's frames, usable as they arrive. */
interface Reel { urls: string[]; done: boolean }

/**
 * Fetches the rendered frames. A shot is one file of WebP pictures back to back, read as
 * a stream, so its first frames can play before the last have arrived.
 */
export class Footage {
  private reels = new Map<string, Reel>();

  constructor(private signal: AbortSignal) {
    signal.addEventListener("abort", () => {
      for (const { urls } of this.reels.values()) urls.forEach(url => URL.revokeObjectURL(url));
      this.reels.clear();
    }, { once: true });
  }

  /** A picture to draw: the frame itself, or the nearest one before it that has arrived. */
  frame(shot: Shot, tall: boolean, index: number): string | undefined {
    const urls = this.reels.get(name(shot, tall))?.urls;
    return urls?.[Math.min(index, urls.length - 1)];
  }

  /** Fetches shots in order of need. The first starts at once; the others wait their turn. */
  want(shots: readonly Shot[], tall: boolean) {
    const [first, ...rest] = shots;
    if (!this.reels.has(name(first, tall))) this.load(name(first, tall));
    if ([...this.reels.values()].some(({ done }) => !done)) return;
    const next = rest.find(shot => !this.reels.has(name(shot, tall)));
    if (next) this.load(name(next, tall));
  }

  /** Counts what has arrived, so a page at rest knows when to draw again. */
  get arrived() {
    let count = 0;
    for (const { urls } of this.reels.values()) count += urls.length;
    return count;
  }

  private async load(id: string) {
    const reel: Reel = { urls: [], done: false }, sizes = prints[id]?.sizes ?? [];
    this.reels.set(id, reel);
    try {
      // The length stands in for a version: a new render makes a new address.
      const response = await fetch(`/film/${id}.film?${sizes.reduce((sum, size) => sum + size, 0)}`, { signal: this.signal });
      if (!response.ok || !response.body) throw Error(`HTTP ${response.status}`);
      const reader = response.body.getReader();
      let parts: Uint8Array<ArrayBuffer>[] = [], held = 0;
      while (reel.urls.length < sizes.length) {
        const { done, value } = await reader.read();
        if (done) throw Error("The film ended early");
        let rest = value;
        while (reel.urls.length < sizes.length && held + rest.length >= sizes[reel.urls.length]) {
          const need = sizes[reel.urls.length] - held;
          reel.urls.push(URL.createObjectURL(new Blob([...parts, rest.subarray(0, need)], { type: "image/webp" })));
          rest = rest.subarray(need);
          parts = [];
          held = 0;
        }
        if (rest.length) { parts.push(rest); held += rest.length; }
      }
    } catch (error) {
      // Frames that did arrive stay usable. With none, a later visit to the shot tries again.
      if (!this.signal.aborted) {
        console.warn(`Could not load ${id}`, error);
        if (!reel.urls.length) setTimeout(() => this.reels.delete(id), 4000);
      }
    } finally {
      reel.done = true;
    }
  }
}
