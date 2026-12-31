import { afterEach, describe, expect, it, vi } from "vitest";
import { FilmMusic } from "@/app/film-music";

function setup() {
  vi.useFakeTimers();
  const gain = { setTargetAtTime: vi.fn(), setValueAtTime: vi.fn(), value: 1 };
  const source = { loop: false, connect: vi.fn(), start: vi.fn() };
  const context = {
    currentTime: 10,
    createGain: () => ({ gain, connect: vi.fn() }),
    createBufferSource: () => source,
    decodeAudioData: vi.fn().mockResolvedValue({}),
    resume: vi.fn().mockResolvedValue(undefined),
    suspend: vi.fn().mockResolvedValue(undefined),
    close: vi.fn().mockResolvedValue(undefined),
  };
  vi.stubGlobal("window", globalThis);
  vi.stubGlobal("AudioContext", class { constructor() { return context; } });
  vi.stubGlobal("fetch", vi.fn().mockResolvedValue(new Response("instrumental")));
  const failed = vi.fn(), music = new FilmMusic(failed);
  const scroll = (top: number) => music.follow({ top, bottom: top + 800, height: 800 }, 800);
  return { context, gain, source, music, failed, scroll };
}

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

describe("landing film background music", () => {
  it("fades with the stage, suspends after the tail and resumes the same loop", async () => {
    const { context, gain, source, music, failed, scroll } = setup();
    scroll(0);
    await vi.advanceTimersByTimeAsync(0);
    expect(source.loop).toBe(true);
    scroll(-400);
    scroll(-800);
    expect(gain.setTargetAtTime.mock.calls.map(([level]) => level)).toEqual([1, 0.5, 0]);
    expect(context.suspend).not.toHaveBeenCalled();
    vi.advanceTimersByTime(700);
    expect(context.suspend).toHaveBeenCalledOnce();
    scroll(-200);
    expect(context.resume).toHaveBeenCalledTimes(2);
    expect(source.start).toHaveBeenCalledOnce();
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
    const { context, music, source, failed, scroll } = setup();
    scroll(0);
    music.pause();
    expect(context.suspend).toHaveBeenCalledOnce();
    music.close();
    await vi.advanceTimersByTimeAsync(0);
    expect(source.start).not.toHaveBeenCalled();
    expect(failed).not.toHaveBeenCalled();
  });
});
