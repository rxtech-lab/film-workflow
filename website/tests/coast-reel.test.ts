import { existsSync } from "node:fs";
import { sceneAt, totalFrames, type Layer } from "@motionswift/wasm";
import { describe, expect, it } from "vitest";
import { isSteady, loop, reel, scene, shotLayers, shots, shotStart, transitionFrames, type Shot } from "@/app/coast-reel";
import {
  appWindow, cameraAt, clips, editorOpacityAt, filmLength, insetOpacitiesAt, matteAt, picture, scenes,
  screenOpacitiesAt, shotAt, shotCues,
} from "@/app/film-script";
import { height, width, type Look } from "@/app/paint";

const looks: Record<string, Look> = { wide: { tall: false, font: "sans-serif" }, tall: { tall: true, font: "sans-serif" } };
const filmed: Shot[] = ["coast", "cut", "shore", "road", "rain", "lighthouse", "beacon"];
const visible = (layers: Layer[], local: number) =>
  layers.filter(layer => layer.from <= local && local < layer.from + layer.duration);
const content = (layers: Layer[]) => layers.map(layer => ({ ...layer, id: "", from: 0, duration: 0 }));

describe.each(Object.entries(looks))("MotionSwift reel, %s", (_, look) => {
  const project = reel(look);

  it("draws something on every frame, and fills the frame in every filmed shot", () => {
    for (let frame = 0; frame < totalFrames(project); frame++) {
      const { scene: current, local, index } = sceneAt(project, frame);
      const [first] = visible(current.layers, local);
      expect(first).toBeDefined();
      if (!filmed.includes(shots[index])) continue;
      expect(first.kind).toBe("image");
      expect(Math.max(first.x, first.y)).toBeLessThanOrEqual(0);
      expect(first.x + first.width!).toBeGreaterThanOrEqual(width - 1e-6);
      expect(first.y + first.height!).toBeGreaterThanOrEqual(height - 1e-6);
    }
  });

  it("only uses pictures that exist, and finite geometry", () => {
    for (const layer of project.scenes.flatMap(({ layers }) => layers)) {
      if (layer.src) expect(existsSync(`public${layer.src}`), layer.src).toBe(true);
      expect([layer.x, layer.y, layer.width ?? 0, layer.height ?? 0, ...layer.points?.flat() ?? []].every(Number.isFinite)).toBe(true);
    }
  });

  it("starts each shot with its whole transition and then loops without a jump", () => {
    shots.forEach((shot, index) => {
      expect(sceneAt(project, shotStart(index))).toMatchObject({ local: 0, index });
      // The renderer caps a transition at half of its scene.
      expect(transitionFrames(shot)).toBeLessThanOrEqual(project.scenes[index].duration / 2);
      expect(shotLayers(shot, look, loop)).toEqual(shotLayers(shot, look, 0));
    });
  });

  it("hands over from the frame a loop was stopped on, in both directions", () => {
    for (const shot of shots.filter(shot => !isSteady(shot))) {
      const { layers, duration } = scene(shot, look, 37);
      const held = content(visible(layers, transitionFrames(shot) + 37));
      expect(content(visible(layers, duration - 1))).toEqual(held);
      expect(content(visible(layers, 0))).toEqual(held);
    }
  });

  it("gives magic move matching outlines to blend", () => {
    let blended = 0;
    project.scenes.slice(1).forEach((next, i) => {
      if (next.transition?.type !== "magic-move") return;
      const from = new Map(visible(project.scenes[i].layers, project.scenes[i].duration - 1).map(layer => [layer.magicId, layer]));
      const pairs = visible(next.layers, 0).filter(layer => layer.magicId && from.has(layer.magicId));
      if (next.name !== "parts") expect(pairs.length, next.name).toBeGreaterThan(0);
      for (const layer of pairs) {
        expect(layer.points?.length, layer.magicId).toBe(from.get(layer.magicId)!.points?.length);
        blended++;
      }
    });
    expect(blended).toBeGreaterThan(40);
  });
});

describe("scroll-driven camera", () => {
  const frames = { desktop: 1440 / 618, phone: 390 / 538 };

  it.each(Object.entries(frames))("opens and closes inside the picture on %s", (_, aspect) => {
    for (const at of [0, filmLength]) {
      const view = cameraAt(at, aspect);
      const viewHeight = view.width / aspect;
      expect(matteAt(at)).toBeCloseTo(0);
      expect(view.x - view.width / 2).toBeGreaterThanOrEqual(picture.x - 1e-6);
      expect(view.x + view.width / 2).toBeLessThanOrEqual(picture.x + picture.width + 1e-6);
      expect(view.y - viewHeight / 2).toBeGreaterThanOrEqual(picture.y - 1e-6);
      expect(view.y + viewHeight / 2).toBeLessThanOrEqual(picture.y + picture.height + 1e-6);
    }
  });

  it.each(Object.entries(frames))("pulls back to show the whole editor on %s", (_, aspect) => {
    const view = cameraAt(6.1, aspect);
    expect(view.width).toBeGreaterThanOrEqual(appWindow.width);
    expect(view.width / aspect).toBeGreaterThanOrEqual(appWindow.height);
    expect(editorOpacityAt(6.1)).toBe(1);
  });

  it("never jumps between camera positions", () => {
    for (let at = 0; at < filmLength; at += 0.01) {
      const from = cameraAt(at, frames.desktop), to = cameraAt(at + 0.01, frames.desktop);
      expect(Math.hypot(to.x - from.x, to.y - from.y) / from.width).toBeLessThan(0.04);
      expect(Math.abs(Math.log(to.width / from.width))).toBeLessThan(0.04);
    }
  });

  it("shows one title at a time and moves through the shots in order", () => {
    scenes.slice(1).forEach((scene, i) => expect(scene.range[0]).toBeGreaterThanOrEqual(scenes[i].range[1]));
    clips.slice(1).forEach((clip, i) => expect(clip.from).toBeGreaterThan(clips[i].from));
    shots.forEach((shot, i) => {
      const [from, to] = shotCues[shot];
      if (i > 0) expect(from).toBeGreaterThanOrEqual(shotCues[shots[i - 1]][1]);
      expect(shotAt(to)).toEqual({ index: i, progress: 1 });
    });
  });

  it("shows an app window only while its matching diagram is in place", () => {
    const matches: Shot[] = ["cards", "model", "desk"];
    for (let at = 0; at <= filmLength; at += 0.01) {
      insetOpacitiesAt(at).forEach((opacity, i) => {
        if (opacity > 0) expect(shotAt(at)).toEqual({ index: shots.indexOf(matches[i]), progress: 1 });
      });
      for (const opacity of [editorOpacityAt(at), ...insetOpacitiesAt(at), ...screenOpacitiesAt(at)]) {
        expect(opacity).toBeGreaterThanOrEqual(-1e-9);
        expect(opacity).toBeLessThanOrEqual(1 + 1e-9);
      }
    }
  });
});
