import { existsSync, statSync } from "node:fs";
import { describe, expect, it } from "vitest";
import { clips, filmLength, matteAt, scenes, windowOpacityAt } from "@/app/film-script";
import { acts, frameAt, loopLength, reels, setFrame, setWindow, windowBox, windowScale, windowSize } from "@/app/movie/cues";
import { frameCount, spotAt } from "@/app/movie/footage";
import marks from "@/app/movie/marks.json";
import { movie, type Pictures } from "@/app/movie/movie";
import type { Paint, Stage } from "@/app/movie/stage";

/** The stage as the page sets it up, on a desktop, a phone, and some awkward windows. */
const screens = { desktop: [1440, 900, 72, 225], wide: [2200, 800, 72, 200], squarish: [1000, 1200, 72, 250], phone: [390, 844, 60, 246] } as const;
function stage(kind: keyof typeof screens, at: number): Stage {
  const [width, height, top, foot] = screens[kind], matte = matteAt(at);
  return {
    width, height, scale: 1, tall: width < height - top - foot, font: "sans-serif", translate: key => key,
    region: { x: 0, y: top * matte, width, height: height - (top + foot) * matte },
  };
}
const all: Pictures = (shot, tall, frame) => `${shot}${tall ? "-tall" : ""}/${frame}`;
const draw = (at: number, kind: keyof typeof screens, t = 1) => movie(at, t, stage(kind, at), all)!;
const numbers = (layer: Paint) => [layer.x, layer.y, layer.width ?? 0, layer.height ?? 0, layer.opacity ?? 1, layer.fontSize ?? 1, ...layer.points?.flat() ?? []];

describe.each(Object.keys(screens) as (keyof typeof screens)[])("the movie on a %s screen", kind => {
  it("fills the space between the mattes with film at every scroll position", () => {
    for (let at = 0; at <= filmLength; at += 0.05) {
      const { region } = stage(kind, at), [film, ...rest] = draw(at, kind, 2 + at);
      expect(film, `at ${at}`).toMatchObject({ kind: "image", opacity: 1 });
      expect(film.x, `at ${at}`).toBeLessThanOrEqual(region.x + 1e-6);
      expect(film.y, `at ${at}`).toBeLessThanOrEqual(region.y + 1e-6);
      expect(film.x + film.width!, `at ${at}`).toBeGreaterThanOrEqual(region.x + region.width - 1e-6);
      expect(film.y + film.height!, `at ${at}`).toBeGreaterThanOrEqual(region.y + region.height - 1e-6);
      const bad = rest.find(layer => !numbers(layer).every(Number.isFinite) || (layer.opacity ?? 1) < -1e-6 || (layer.opacity ?? 1) > 1 + 1e-6);
      expect(bad, `at ${at}`).toBeUndefined();
    }
  });

  it("never uses a plain rectangle, which would make the renderer flush its canvas", () => {
    for (let at = 0; at <= filmLength; at += 0.1) {
      for (const layer of draw(at, kind)) if (layer.kind === "shape") expect(layer.points?.length).toBeGreaterThan(2);
    }
  });

  it("is a function of scroll and time alone", () => {
    for (const at of [0.8, 4.4, 6.5, 12.7, 20.6]) expect(draw(at, kind, 5)).toEqual(draw(at, kind, 5));
  });
});

describe("the footage", () => {
  it("has every frame the movie asks for, wide and tall", () => {
    for (const tall of [false, true]) for (const { shot, from, to } of reels) for (let at = from; at <= to; at += 0.02) {
      const frame = frameAt(shot, at, at * 3);
      expect(frame).toBeGreaterThanOrEqual(0);
      expect(frame, `${shot} at ${at}`).toBeLessThan(frameCount(shot, tall));
    }
    for (const shot of ["coast", "shore", "road", "rain", "beacon"] as const) expect(frameCount(shot, false)).toBe(loopLength);
  });

  it("matches the index the player cuts it up with", () => {
    for (const [name, { sizes }] of Object.entries(marks as unknown as Record<string, { sizes: number[] }>)) {
      expect(statSync(`public/film/${name}.film`).size, name).toBe(sizes.reduce((sum, size) => sum + size, 0));
    }
  });

  it("is listed for every shot on screen, so it is fetched in time", () => {
    for (let at = 0; at <= filmLength; at += 0.02) {
      const listed = reels.filter(({ from, to }) => at >= from - 1e-9 && at <= to + 1e-9).map(({ shot }) => shot);
      for (const { kind, src } of draw(at, "desktop")) if (kind === "image") expect(listed, `at ${at}`).toContain(src!.split("/")[0]);
    }
  });

  it("keeps the last picture up until a frame arrives, and falls back within a dissolve", () => {
    expect(movie(5, 0, stage("desktop", 5), () => undefined)).toBeUndefined();
    const half = movie(0.55, 0, stage("desktop", 0.55), shot => shot === "edit" ? "edit" : undefined);
    expect(half).toHaveLength(1);
    expect(half![0].opacity).toBe(1);
  });
});

describe("the scroll script", () => {
  it("shows one title at a time, and moves forward", () => {
    scenes.slice(1).forEach((scene, i) => expect(scene.range[0]).toBeGreaterThanOrEqual(scenes[i].range[1]));
    clips.slice(1).forEach((clip, i) => expect(clip.from).toBeGreaterThan(clips[i].from));
    const order = Object.values(acts);
    expect([...order].sort((a, b) => a - b)).toEqual(order);
  });

  it("only uses pictures that exist", () => {
    for (const still of [...scenes.map(scene => scene.still), ...clips.map(clip => `/videos/${clip.still}.webp`), "/images/three.webp"]) {
      expect(existsSync(`public${still}`), still).toBe(true);
    }
  });

  it("keeps the 3D editor inside a wide stage while it is shown", () => {
    const { region } = stage("desktop", 15.7), box = windowBox(region, false);
    expect(box.y).toBeGreaterThanOrEqual(region.y);
    expect(box.y + box.height).toBeLessThanOrEqual(region.y + region.height);
    expect(windowOpacityAt(setWindow.from)).toBe(0);
    expect(windowOpacityAt((setWindow.from + setWindow.to) / 2)).toBe(1);
    expect(windowOpacityAt(setWindow.to)).toBe(0);
  });

  it("lines the rendered set up with the model in the 3D editor", () => {
    for (const kind of ["desktop", "phone"] as const) {
      const here = stage(kind, 15.24), [film] = draw(15.24, kind), box = windowBox(here.region, here.tall);
      expect(film.width).toBeCloseTo(setFrame[here.tall ? "tall" : "wide"].width * windowScale(here.region, here.tall), 1);
      // The tower stands at 706 of 1280 across the screenshot's camera view, which spans 445 to 968.
      const [x, y] = spotAt("set", here.tall, "tower", 63)!, scale = box.width / windowSize.width;
      expect(Math.abs((film.x + x * film.width! - box.x) / scale - 678.5)).toBeLessThan(8);
      expect(Math.abs((film.y + y * film.height! - box.y) / scale - 243)).toBeLessThan(12);
    }
  });
});
