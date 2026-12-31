import type { Project, Scene } from "@motionswift/wasm";
import { cards, desk, flow, model, parts, plan, programFrame, strip } from "./diagrams";
import { film, filmed } from "./footage";
import { black, height, width, type Look, type Paint } from "./paint";

export const fps = 24;
/** Every shot repeats seamlessly after this many frames. */
export const loop = 4 * fps;

/** The film in order. A shot begins with a transition of this many frames. */
const dissolve = { type: "crossfade", duration: 12 } as const;
const magicMove = { type: "magic-move", duration: 48 } as const;
const transitions = {
  coast: dissolve,
  plan: magicMove, cards: magicMove, strip: magicMove, cut: magicMove,
  shore: dissolve, road: dissolve, rain: dissolve,
  parts: magicMove, model: magicMove, lighthouse: magicMove,
  flow: magicMove, desk: magicMove, beacon: magicMove,
};

export type Shot = keyof typeof transitions;
export const shots = Object.keys(transitions) as Shot[];
export const transitionFrames = (shot: Shot) => transitions[shot].duration;

const paint: Record<Shot, (look: Look, phase: number) => Paint[]> = {
  coast: (_, phase) => filmed("coast", phase),
  plan, cards, strip,
  cut: (_, phase) => filmed("coast", phase),
  shore: (_, phase) => film.shore(phase),
  road: (_, phase) => film.road(phase),
  rain: (_, phase) => film.rain(phase),
  parts, model,
  lighthouse: (look, phase) => [...filmed("lighthouse", phase), ...programFrame(look)],
  flow, desk,
  beacon: (look, phase) => [...filmed("lighthouse", phase), ...programFrame(look)],
};

/** Diagrams that hold still between their moves. */
const steady: Shot[] = ["plan", "cards", "parts", "model", "desk"];
export const isSteady = (shot: Shot) => steady.includes(shot);

export const shotLayers = (shot: Shot, look: Look, step: number) => paint[shot](look, step % loop / loop);

/**
 * One shot: its transition, one loop, and a last frame for the next shot's
 * transition to start from. Both ends show the step the loop was `held` on, so
 * a shot can hand over at any moment, in either direction, without a jump.
 */
export function scene(shot: Shot, look: Look, held = 0): Scene {
  const lead = transitionFrames(shot);
  const length = lead + loop + 1;
  const frames = isSteady(shot) ? [{ step: 0, from: 0, duration: length }] : [
    { step: held, from: 0, duration: lead },
    ...Array.from({ length: loop }, (_, step) => ({ step, from: lead + step, duration: 1 })),
    { step: held, from: length - 1, duration: 1 },
  ];
  return {
    id: shot, name: shot, composition: "Blank", duration: length, background: black,
    transition: transitions[shot],
    layers: frames.flatMap(({ step, from, duration }) => shotLayers(shot, look, step).map((layer, i) => ({
      ...layer, id: `${shot}-${from}-${i}`, name: `${shot} ${i}`, from, duration, expressions: {},
    }))),
  };
}

export function shotStart(index: number) {
  return shots.slice(0, index).reduce((sum, shot) => sum + transitionFrames(shot) + loop + 1, 0);
}

export function reel(look: Look): Project {
  return {
    version: 1, id: "northbound", name: "Northbound", width, height, fps,
    revision: 0, playhead: 0, assets: [], scenes: shots.map(shot => scene(shot, look)),
  };
}
