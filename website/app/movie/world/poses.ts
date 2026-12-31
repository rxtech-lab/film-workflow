import { PerspectiveCamera, Vector3 } from "three";
import type { Shot } from "../cues";
import { mix, ramp, type Point, type Stage } from "../stage";
import { smooth } from "./noise";

/**
 * Where the camera is in every shot. World units are metres, with z up. `lens` is a focal
 * length on a 36 mm wide frame, or a 36 mm tall one for portrait screens.
 */
export interface View { eye: Vector3; to: Vector3; lens: number }
export const v = (x: number, y: number, z: number) => new Vector3(x, y, z);
type Key = readonly [frame: number, eye: Vector3, to: Vector3, lens: number];

function along(keys: readonly Key[], f: number): View {
  const next = keys.findIndex(([at]) => f <= at), b = keys[next < 0 ? keys.length - 1 : next], a = next > 0 ? keys[next - 1] : b;
  const p = a === b ? 1 : ramp(f, a[0], b[0]);
  return { eye: a[1].clone().lerp(b[1], p), to: a[2].clone().lerp(b[2], p), lens: mix(a[3], b[3], p) };
}
/** How far back a camera sits for a 16:9 screen this wide to fill the picture. */
const facing = (width: number, tall: boolean) => (tall ? width * 9 / 16 : width) * 35 / 36 / 1.03;

// The editing room

export const seconds = [4, 3, 5, 4, 5];
export const second = (n: number) => -4 + n * 0.4;
export const bigScreen = { width: 4.7, middle: v(0.5, 2.55, 0.42 + 4.7 * 9 / 32) };
export const airScreen = (tall: boolean) => tall ? { width: 3.5, middle: v(0, 2.2, 1.62 + 3.5 * 9 / 32) } : { width: 4.3, middle: v(1, 2.55, 1.02 + 4.3 * 9 / 32) };

export interface Tile { middle: Vector3; width: number; height: number; tilt: number; turn: number }
function boarded(i: number, tall: boolean): Tile {
  if (tall) return { middle: v(i < 4 ? (i % 2 - 0.5) * 1.56 : 0, 0.9, 2.42 - Math.floor(i / 2) * 0.92), width: 1.42, height: 1.42 * 9 / 16, tilt: 88 * Math.PI / 180, turn: 0 };
  const off = i - 2;
  return { middle: v(off * 1.56, 0.55 - 0.1 * off * off, 0.56), width: 1.46, height: 1.46 * 9 / 16, tilt: 80 * Math.PI / 180, turn: -off * 0.12 };
}
export const trimAt = (f: number) => ramp(f, 146, 154);
/** A clip on its way from the storyboard to its place on the timeline. */
export function tile(i: number, f: number, tall: boolean): Tile {
  const trim = trimAt(f), start = [0, 4, 7, 12, 16 - trim][i], long = seconds[i] - (i === 3 ? trim : 0), go = ramp(f, 76 + i * 4, 100 + i * 4), from = boarded(i, tall);
  const lift = i === 3 ? 0.16 * (ramp(f, 140, 146) - ramp(f, 154, 160)) : 0;
  const middle = from.middle.clone().lerp(v(second(start + long / 2), 0, 0.066), go);
  middle.z += Math.sin(Math.PI * go) * 0.55 + lift;
  return { middle, width: mix(from.width, long * 0.4 - 0.036, go), height: mix(from.height, 1.06, go), tilt: from.tilt * (1 - go), turn: from.turn * (1 - go) };
}
export const castAt = (tall: boolean) => ([[-1.75, -1.15], [0, -0.95], [1.85, -1.2]] as const).map(([x, y]) => tall ? v(x * 0.46, y - 0.15, 0) : v(x, y, 0));

function editKeys(tall: boolean): Key[] {
  const first = boarded(0, tall), s = Math.sin(first.tilt), normal = v(Math.sin(first.turn) * s, -Math.cos(first.turn) * s, Math.cos(first.tilt));
  const near = first.middle.clone().addScaledVector(normal, 0.066 + facing(first.width - 0.06, tall)), M = bigScreen.middle, into = M.clone().add(v(0, -facing(4.7, tall), 0));
  return tall
    ? [[0, near, first.middle, 35], [30, v(-1, -5, 1.9), v(0, 0.8, 1.42), 32], [76, v(0.8, -5, 2), v(0, 0.8, 1.36), 32], [104, v(-5.4, -4.6, 5.6), v(0, 0.35, -0.3), 27], [120, v(-5.5, -4.4, 5.5), v(0, 0.35, -0.3), 27],
      [142, v(-4.2, -5.4, 4), v(-0.65, 0.7, 0.55), 25], [168, v(-3.2, -5.8, 3.7), v(-0.35, 0.7, 0.62), 25], [191, into, M, 35]]
    : [[0, near, first.middle, 35], [30, v(-1.7, -6.5, 1.85), v(-0.08, 0.2, 0.4), 29], [76, v(1.4, -6.4, 2.05), v(0.08, 0.2, 0.36), 29], [104, v(0.9, -5.6, 5.2), v(0.2, 0.3, 0), 32], [120, v(0.3, -5.6, 5.1), v(0.2, 0.25, 0), 32],
      [142, v(-2.7, -6.3, 3.35), v(0.02, 0.62, 0.72), 29], [168, v(-1.7, -6.5, 3.05), v(0.12, 0.62, 0.78), 29], [191, into, M, 35]];
}
function soundKeys(tall: boolean): Key[] {
  const M = bigScreen.middle, into: Key = [0, M.clone().add(v(0, -facing(4.7, tall), 0)), M, 35];
  return tall ? [into, [18, v(-2.4, -4.4, 1.7), v(0.4, 0.2, 0.62), 28], [39, v(-0.9, -4.3, 1.5), v(0.9, 0.2, 0.66), 28]]
    : [into, [18, v(-2.6, -4.6, 1.25), v(0.5, -0.3, 0.42), 38], [39, v(-0.7, -4.2, 0.95), v(1.5, -0.2, 0.46), 40]];
}
function liveKeys(tall: boolean): Key[] {
  const { width, middle: P } = airScreen(tall), into = P.clone().add(v(0, -facing(width, tall), 0));
  return tall ? [[0, into, P, 35], [24, v(-0.75, -5.8, 2.1), v(0, 1.2, 1.55), 27], [66, v(0.75, -5.8, 2.2), v(0, 1.2, 1.55), 27], [83, into, P, 35]]
    : [[0, into, P, 35], [24, v(-2, -6.4, 1.85), v(-0.35, 1.2, 1.36), 27], [66, v(1.1, -6.5, 2.05), v(-0.1, 1.2, 1.36), 27], [83, into, P, 35]];
}

/** The desk's small screens: a preview, then the four sources. */
export function deskScreens(tall: boolean): { width: number; middle: Vector3 }[] {
  const at = (width: number, x: number, y: number, low: number) => ({ width, middle: v(x, y, low + width * 9 / 32) });
  return tall ? [at(1.66, -0.92, 2.1, 0.52), ...[0, 1, 2, 3].map(k => at(0.8, 0.42 + k % 2 * 0.96, 2.1, 1.02 - Math.floor(k / 2) * 0.6))]
    : [at(2.5, -2.72, 2.3, 2.02), ...[0, 1, 2, 3].map(k => at(1.18, -3.38 + k % 2 * 1.32, 2.3, 1.12 - Math.floor(k / 2) * 0.82))];
}
export const micAt = (tall: boolean) => tall ? v(-1.15, -1.5, 1.3) : v(-2.75, -1.5, 1.3);

// The set

export const parts = {
  ground: [v(1.2, 0.4, 0), v(0, 0, -3.4), 0], rockA: [v(-3.9, -1.7, 0.02), v(0, 0, 7.5), 1], rockB: [v(5.6, -1.9, -0.02), v(0, 0, 7.5), 1.4], tower: [v(0, 0, 0), v(0, 0, 8.5), 2],
  house: [v(2.9, 0.5, 0.75), v(0, 0, 9), 3], eaves: [v(2.9, 0.5, 1.5), v(0, 0, 9), 4], gallery: [v(0, 0, 5.95), v(0, 0, 7), 4.4], lantern: [v(0, 0, 6.15), v(0, 0, 7), 5.2], roof: [v(0, 0, 7.05), v(0, 0, 6.6), 6],
} as const satisfies Record<string, readonly [home: Vector3, away: Vector3, order: number]>;
export type Part = keyof typeof parts;
/** Each part lowers into place in turn. `f` runs from 0 to 63. */
export function partAt(part: Part, f: number) {
  const [home, away, order] = parts[part], p = Math.min(1, Math.max(0, (f / 63 - 0.02 - order * 0.095) / 0.24)), left = (1 - p) ** 3;
  const place = home.clone().addScaledVector(away, left);
  place.z += 0.02 * Math.sin(p * Math.PI * 3) * (1 - p);
  return place;
}
/** The camera circles the set while it is put together, then moves in as the lamp comes on. `f` runs to 90. */
function setView(f: number, tall: boolean): View {
  const u = f / 63, turned = mix(-1.5, 0.35, ramp(u, 0, 1.43) * 0.55 + Math.min(1, u / 1.43) * 0.45), near = ramp(u, 0.75, 1.43), arm = mix(24, 17.5, near), a = turned - 0.23, high = mix(9, 4.6, ramp(u, 0, 1.2));
  return { eye: v(1 + Math.sin(a) * arm, 0.4 - Math.cos(a) * arm, high), to: v(1.1, 0.4, mix(3.1, 3.7, near)), lens: tall ? mix(34, 31, near) : mix(38, 33, near) };
}

// The places

/** The mountain road: how far east it runs, how high it is, and where the car is on it. */
export const bend = (y: number) => 15 * Math.sin((y - 6) / 34) * smooth((y + 30) / 60) + 0.0009 * Math.max(0, y - 90) ** 2;
export const climb = (y: number) => 0.040 * Math.min(y, 200) + 1.6 * Math.sin(y / 47) + 0.00035 * Math.min(140, Math.max(0, y - 60)) ** 2;
export const carAt = (f: number) => 2 + 74 * f;

/** From one framing to another as the page scrolls. */
const move = (a: View, b: View, f: number): View => ({ eye: a.eye.lerp(b.eye, f), to: a.to.lerp(b.to, f), lens: mix(a.lens, b.lens, f) });
function chase(f: number, tall: boolean): View {
  const y = carAt(f), from = y - mix(19, 13, f), high = mix(6.2, 3.1, f);
  return { eye: v(bend(from) + mix(5.6, 2.2, f) * (tall ? 0.7 : 1), from, climb(from) + high), to: v(mix(bend(y + 18), bend(y) + 1.6, 0.45), y + 14, climb(y + 14) + mix(2.2, 1.9, f)), lens: mix(28, 32, f) };
}

export function viewOf(shot: Shot, f: number, tall: boolean): View {
  switch (shot) {
    case "coast": return move({ eye: v(114, 2, 5), to: tall ? v(16, 92, 21) : v(11, 92, 21), lens: tall ? 30 : 28 }, { eye: v(88, 22, 15), to: v(24, 95, 29), lens: 32 }, f);
    case "beacon": return move({ eye: v(104, 6, 5), to: tall ? v(18, 92, 27) : v(10, 92, 26), lens: tall ? 30 : 27 }, { eye: v(74, 30, 24), to: v(27, 95, 35), lens: 30 }, f);
    case "shore": return tall ? move({ eye: v(5.6, 0.4, 1.35), to: v(3.2, 40, 4.6), lens: 30 }, { eye: v(6.4, 22, 1.7), to: v(3.6, 62, 7), lens: 30 }, f) : move({ eye: v(4.6, 0.6, 1.1), to: v(-1.8, 40, 4), lens: 30 }, { eye: v(6.0, 24, 1.7), to: v(-4.4, 64, 8), lens: 30 }, f);
    case "road": return chase(f, tall);
    case "rain": return { eye: v(0, 0, 0), to: v(0, 1, 0), lens: mix(31, 38, f) };
    case "edit": return along(editKeys(tall), f);
    case "sound": return along(soundKeys(tall), f);
    case "live": return along(liveKeys(tall), f);
    case "set": return setView(f, tall);
  }
}

/**
 * Points a camera at the stage. The view covers the region clear of the titles, and carries on
 * past it to the edges of the stage. `zoom` pushes in on the picture.
 */
export function aim(camera: PerspectiveCamera, view: View, { region, width, height, tall }: Pick<Stage, "region" | "width" | "height" | "tall">, zoom = 1) {
  const across = tall ? 20.25 : 36, down = tall ? 36 : 20.25;
  const scale = Math.max(region.width / across, region.height / down) * zoom;
  camera.up.set(0, 0, 1);
  camera.position.copy(view.eye);
  camera.lookAt(view.to);
  camera.fov = 2 * Math.atan(region.height / scale / 2 / view.lens) * 180 / Math.PI;
  camera.aspect = region.width / region.height;
  camera.setViewOffset(region.width, region.height, -region.x, -region.y, width, height);
  camera.updateMatrixWorld();
  return camera;
}

/** Things worth labelling, and where they are. */
export function landmarks(shot: Shot, f: number, tall: boolean): Record<string, Vector3> {
  const found: Record<string, Vector3> = {};
  if (shot === "edit") {
    for (let i = 0; i < 5; i++) {
      const { middle, width, height, tilt, turn } = tile(i, f, tall);
      found[`top${i}`] = middle.clone().add(v(-width / 2 * Math.cos(turn), -width / 2 * Math.sin(turn), height / 2 * Math.sin(tilt) + 0.03));
      found[`clip${i}`] = middle.add(v(-width / 2, -0.62 * Math.cos(tilt), -0.44 * Math.sin(tilt)));
    }
    for (const n of [0, 5, 10, 15, 20]) found[`s${n}`] = v(second(n), 0.98, 0);
    castAt(tall).forEach((place, i) => { found[["traveler", "coastline", "sedan"][i]] = place.add(v(0, -0.3, 0)); });
  } else if (shot === "set") {
    found.roof = partAt("roof", f).add(v(0, 0, 0.5));
    found.lantern = partAt("lantern", f).add(v(0, 0, 0.45));
    found.tower = partAt("tower", f).add(v(0, 0, 3.4));
    found.house = partAt("house", f);
  } else if (shot === "live") {
    const { width, middle } = airScreen(tall), w = width / 2, h = w * 9 / 16, [preview] = deskScreens(tall);
    found.tl = middle.clone().add(v(-w, 0, h));
    found.tr = middle.clone().add(v(w, 0, h));
    found.br = middle.clone().add(v(w, 0, -h));
    found.bl = middle.clone().add(v(-w, 0, -h));
    found.preview = preview.middle.add(v(-preview.width / 2, 0, preview.width * 9 / 32));
    found.mic = micAt(tall).add(v(0.25, 0, 0.45));
  }
  return found;
}

const scout = new PerspectiveCamera();
/** Where the landmarks of a shot are on the canvas. */
export function spots(shot: Shot, f: number, stage: Stage): Record<string, Point> {
  aim(scout, viewOf(shot, f, stage.tall), stage);
  return Object.fromEntries(Object.entries(landmarks(shot, f, stage.tall)).map(([name, place]) => {
    const { x, y } = place.project(scout);
    return [name, [(x + 1) / 2 * stage.width, (1 - y) / 2 * stage.height]];
  }));
}
