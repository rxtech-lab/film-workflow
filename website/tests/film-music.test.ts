import { afterEach, describe, expect, it, vi } from "vitest";
import { FilmMusic, sectionAt, sections, smoothLoops } from "@/app/film-music";
import { acts, movieLength } from "@/app/movie/cues";

const rate = 100;

function setup() {
  vi.useFakeTimers();
  const param = () => ({ setTargetAtTime: vi.fn(), setValueAtTime: vi.fn(), value: 1 });
  const gains: { gain: ReturnType<typeof param>; connect: () => void; disconnect: () => void }[] = [];
  const sources: { loop: boolean; loopStart: number; loopEnd: number; start: ReturnType<typeof vi.fn>; stop: ReturnType<typeof vi.fn>; connect: () => void; onended?: () => void }[] = [];
  const samples = new Float32Array(62 * rate);
  const context = {
    currentTime: 10,
    createGain: () => { const node = { gain: param(), connect: vi.fn(), disconnect: vi.fn() }; gains.push(node); return node; },
    createBufferSource: () => { const node = { loop: false, loopStart: 0, loopEnd: 0, connect: vi.fn(), start: vi.fn(), stop: vi.fn() }; sources.push(node); return node; },
    decodeAudioData: vi.fn().mockResolvedValue({ numberOfChannels: 1, sampleRate: rate, getChannelData: () => samples }),
    resume: vi.fn().mockResolvedValue(undefined),
    suspend: vi.fn().mockResolvedValue(undefined),
    close: vi.fn().mockResolvedValue(undefined),
  };
  vi.stubGlobal("window", globalThis);
  vi.stubGlobal("AudioContext", class { constructor() { return context; } });
  vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response("instrumental")));
  const failed = vi.fn(), music = new FilmMusic(failed);
  const scroll = (top: number, at = 0) => music.follow({ top, bottom: top + 800, height: 800 }, 800, at);
  /** Lets time pass for the timers and the audio clock alike. */
  const wait = async (ms: number) => { context.currentTime += ms / 1000; await vi.advanceTimersByTimeAsync(ms); };
  // The first gain is the overall level. After it, each section has one.
  return { context, level: gains[0].gain, gains, sources, music, failed, scroll, wait };
}

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

describe("landing film background music", () => {
  it("fades with the stage, suspends after the tail and resumes the same loop", async () => {
    const { context, level, sources, music, failed, scroll, wait } = setup();
    scroll(0);
    await wait(0);
    expect(sources[0]).toMatchObject({ loop: true, loopStart: 2.31, loopEnd: 8.31 });
    scroll(-400);
    scroll(-800);
    expect(level.setTargetAtTime.mock.calls.map(([value]) => value)).toEqual([1, 0.5, 0]);
    expect(context.suspend).not.toHaveBeenCalled();
    await wait(700);
    expect(context.suspend).toHaveBeenCalledOnce();
    scroll(-200);
    expect(context.resume).toHaveBeenCalledTimes(2);
    expect(sources).toHaveLength(1);
    expect(sources[0].start).toHaveBeenCalledOnce();
    expect(failed).not.toHaveBeenCalled();
    music.close();
  });

  it("cancels pending pauses on a quick return and when the page closes", () => {
    const { context, music, scroll } = setup();
    scroll(0);
    scroll(-1000);
    vi.advanceTimersByTime(100);
    scroll(0);
    vi.advanceTimersByTime(800);
    expect(context.suspend).not.toHaveBeenCalled();
    scroll(-900);
    music.close();
    vi.runAllTimers();
    expect(context.suspend).not.toHaveBeenCalled();
    expect(context.close).toHaveBeenCalledOnce();
  });

  it("pauses immediately on request and ignores late loading after cleanup", async () => {
    const { context, music, sources, failed, scroll } = setup();
    scroll(0);
    music.pause();
    expect(context.suspend).toHaveBeenCalledOnce();
    music.close();
    await vi.advanceTimersByTimeAsync(0);
    expect(sources).toHaveLength(0);
    expect(failed).not.toHaveBeenCalled();
  });

  it("crossfades to the next section on a beat, and back to the start of the earlier one", async () => {
    const { gains, sources, scroll, wait } = setup();
    scroll(0);
    await wait(0);
    const [first] = sources[0].start.mock.calls[0];
    await wait(3300);
    scroll(0, acts.timeline + 0.1);
    await wait(200);
    const [second, offset] = sources[1].start.mock.calls[0];
    expect(offset).toBe(sections[1].start);
    expect(second - first).toBeCloseTo(4);
    expect(gains[1].gain.setTargetAtTime).toHaveBeenCalledWith(0, second, expect.any(Number));
    expect(gains[2].gain.setTargetAtTime).toHaveBeenCalledWith(1, second, expect.any(Number));
    expect(sources[0].stop.mock.calls[0][0]).toBeGreaterThan(second);

    await wait(5000);
    scroll(0, 2);
    await wait(200);
    const [third, back] = sources[2].start.mock.calls[0];
    expect(back).toBe(sections[0].start);
    expect(third - first).toBeCloseTo(Math.round(third - first));
  });

  it("changes once after a fast scroll, and not at all if the page comes back", async () => {
    const { sources, scroll, wait } = setup();
    scroll(0);
    await wait(1000);
    for (const at of [6, 8, 12, 14, 20]) { scroll(0, at); await wait(50); }
    await wait(200);
    expect(sources).toHaveLength(2);
    expect(sources[1].start.mock.calls[0][1]).toBe(sections[5].start);
    await wait(3000);
    scroll(0, 14);
    await wait(50);
    scroll(0, 20);
    await wait(1000);
    expect(sources).toHaveLength(2);
  });

  it("drops a section that was replaced before its beat", async () => {
    const { sources, scroll, wait } = setup();
    scroll(0);
    await wait(100);
    scroll(0, 6);
    await wait(200);
    scroll(0, 9);
    await wait(200);
    expect(sources).toHaveLength(3);
    expect(sources[1].stop).toHaveBeenCalledWith();
  });

  it("lets the ending ring out, and plays it again when sound is turned back on", async () => {
    const { music, sources, scroll, wait } = setup();
    scroll(0, movieLength);
    await wait(0);
    expect(sources[0].loop).toBe(false);
    sources[0].onended!();
    scroll(0, movieLength);
    expect(sources).toHaveLength(1);
    music.pause();
    scroll(0, movieLength);
    expect(sources).toHaveLength(2);
  });
});

describe("the score", () => {
  it("finds the section for each part of the film, and holds it at a boundary", () => {
    expect([0, 5, 8, 11.5, 15, 20, movieLength].map(at => sectionAt(at))).toEqual([0, 1, 2, 3, 4, 5, 6]);
    expect(sectionAt(acts.timeline + 0.02, 0)).toBe(0);
    expect(sectionAt(acts.timeline - 0.02, 1)).toBe(1);
    expect(sectionAt(acts.timeline + 0.1, 0)).toBe(1);
    expect(sectionAt(acts.live + 0.02, 0)).toBe(5);
  });

  it("repeats in whole beats, without loops overlapping", () => {
    const loops = sections.flatMap(({ loop }) => loop ? [loop] : []).sort(([a], [b]) => a - b);
    loops.forEach(([from, to], i) => {
      expect(to - from).toBeCloseTo(Math.round(to - from));
      if (i) expect(from).toBeGreaterThanOrEqual(loops[i - 1][1]);
    });
  });

  it("ends each loop on what leads into its beginning", () => {
    const samples = Float32Array.from({ length: 62 * rate }, (_, i) => i), original = samples.slice();
    smoothLoops(samples, rate);
    for (const { loop } of sections) if (loop) {
      const [from, to] = loop.map(time => Math.round(time * rate));
      expect(samples[to - 1]).toBeCloseTo(original[from - 1], 1);
      expect(samples[to - 30]).toBe(original[to - 30]);
    }
  });
});
