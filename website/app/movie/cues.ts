import { clamp } from "./stage";

/** Scroll positions the page and the movie share. This file stays small: it loads before the movie does. */
export const movieLength = 23.3;

/** When each act starts to take over from the one before. */
export const acts = {
  board: 0.4, ruler: 3.35, timeline: 4.95, captions: 7.72, road: 9.05, rain: 11.08, sound: 11.95, set: 13.35, beacon: 16.3, live: 19, finale: 22.35,
} as const;

export type Shot = "coast" | "shore" | "road" | "rain" | "beacon" | "edit" | "sound" | "set" | "live";
/** The shots in the order they are needed, and how far each one reaches. */
export const reels: readonly { shot: Shot; from: number; to: number }[] = [
  { shot: "coast", from: 0, to: 0.7 }, { shot: "edit", from: acts.board, to: 7.9 }, { shot: "shore", from: acts.captions, to: 9.35 },
  { shot: "road", from: acts.road, to: acts.rain }, { shot: "rain", from: acts.rain, to: 12.12 }, { shot: "sound", from: acts.sound, to: 13.52 },
  { shot: "set", from: acts.set, to: 16.95 }, { shot: "beacon", from: acts.beacon, to: 19.17 }, { shot: "live", from: acts.live, to: 22.52 },
  { shot: "beacon", from: acts.finale, to: movieLength },
];

/** Where a shot is in its move at each scroll position: rooms count in frames, places from 0 to 1. */
const keys: Record<Shot, readonly (readonly [at: number, frame: number])[]> = {
  coast: [[0, 0], [0.7, 1]],
  shore: [[7.75, 0], [9.35, 1]],
  road: [[9.0, 0], [11.08, 1]],
  rain: [[11.08, 0], [12.1, 1]],
  beacon: [[16.3, 0], [19.17, 0.8], [22.35, 0.8], [23.3, 1]],
  edit: [[0.55, 0], [1.4, 30], [3.35, 76], [4.05, 104], [4.95, 120], [5.8, 142], [7.05, 168], [7.75, 191]],
  sound: [[12, 0], [12.55, 18], [13.4, 39]],
  set: [[13.4, 0], [15.2, 63], [16.95, 90]],
  live: [[19.05, 0], [19.75, 24], [21.8, 66], [22.4, 83]],
};
/** The scroll moves every camera, and everything that has a story to tell. */
export function frameAt(shot: Shot, at: number) {
  const path = keys[shot], next = path.findIndex(([position]) => at < position);
  if (next === 0) return path[0][1];
  if (next < 0) return path[path.length - 1][1];
  const [a, from] = path[next - 1], [b, to] = path[next];
  return from + (to - from) * clamp((at - a) / (b - a));
}
