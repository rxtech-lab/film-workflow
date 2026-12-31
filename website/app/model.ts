import { polygon, type Paint, type Point, type Rect } from "./paint";

/**
 * The lighthouse from the 3D editor screenshot, rebuilt from the same
 * primitives and seen through the same camera, so the diagram lines up with it.
 */
type Vector = [x: number, y: number, z: number];

const eye: Vector = [-4.611, -22.821, 6.116];
const tilt = 84.032 * Math.PI / 180, pan = -13.609 * Math.PI / 180;
/** A 50 mm lens on a 36 mm sensor. */
const focal = 50 / 36;
const right: Vector = [Math.cos(pan), Math.sin(pan), 0];
const up: Vector = [-Math.sin(pan) * Math.cos(tilt), Math.cos(pan) * Math.cos(tilt), Math.sin(tilt)];
const forward: Vector = [-Math.sin(pan) * Math.sin(tilt), Math.cos(pan) * Math.sin(tilt), -Math.cos(tilt)];

const dot = (a: Vector, b: Vector) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
const add = (a: Vector, b: Vector): Vector => [a[0] + b[0], a[1] + b[1], a[2] + b[2]];

export function project(point: Vector, view: Rect): Point {
  const ray: Vector = [point[0] - eye[0], point[1] - eye[1], point[2] - eye[2]];
  const scale = focal * view.width / dot(ray, forward);
  return [view.x + view.width / 2 + dot(ray, right) * scale, view.y + view.height / 2 - dot(ray, up) * scale];
}

/** The outline of a convex solid is the hull of its projected corners. */
function hull(points: Point[]) {
  const sorted = [...points].sort((a, b) => a[0] - b[0] || a[1] - b[1]);
  const half = (list: Point[]) => {
    const edge: Point[] = [];
    for (const p of list) {
      while (edge.length > 1) {
        const [a, b] = edge.slice(-2);
        if ((b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0]) > 0) break;
        edge.pop();
      }
      edge.push(p);
    }
    return edge.slice(0, -1);
  };
  return [...half(sorted), ...half(sorted.reverse())];
}

/** Resampled to a fixed count, so magic move can blend one outline into another. */
function outline(points: Point[], count = 100) {
  const corners = hull(points);
  const lengths = corners.map((p, i) => {
    const next = corners[(i + 1) % corners.length];
    return Math.hypot(next[0] - p[0], next[1] - p[1]);
  });
  const step = lengths.reduce((sum, length) => sum + length, 0) / (count - corners.length);
  const extra = lengths.map(length => Math.floor(length / step));
  let spare = count - corners.length - extra.reduce((sum, n) => sum + n, 0);
  return corners.flatMap((p, i): Point[] => {
    const next = corners[(i + 1) % corners.length];
    const parts = extra[i] + 1 + (spare-- > 0 ? 1 : 0);
    return Array.from({ length: parts }, (_, k) =>
      [p[0] + (next[0] - p[0]) * k / parts, p[1] + (next[1] - p[1]) * k / parts]);
  });
}

function ring([x, y, z]: Vector, rx: number, ry: number): Vector[] {
  return Array.from({ length: 36 }, (_, i) => {
    const angle = i / 36 * 2 * Math.PI;
    return [x + rx * Math.cos(angle), y + ry * Math.sin(angle), z];
  });
}

type Face = { corners: Vector[]; fill: string[]; angle?: number };
type Solid = { id: string; faces: Face[] };

const cylinder = (at: Vector, rx: number, ry: number, half: number, fill: string[]): Face =>
  ({ corners: [...ring(add(at, [0, 0, half]), rx, ry), ...ring(add(at, [0, 0, -half]), rx, ry)], fill });
const cone = (at: Vector, rx: number, ry: number, half: number, fill: string[]): Face =>
  ({ corners: [...ring(add(at, [0, 0, -half]), rx, ry), add(at, [0, 0, half])], fill });
const rock = (at: Vector, rx: number, ry: number, rz: number): Face => ({
  corners: [-0.8, -0.5, 0, 0.3, 0.6, 0.85, 1].flatMap(h =>
    ring(add(at, [0, 0, h * rz]), rx * Math.sqrt(1 - h * h), ry * Math.sqrt(1 - h * h))),
  fill: ["#5f6b75", "#2f363c"], angle: 90,
});

const solids: Solid[] = [
  { id: "ground", faces: [
    cylinder([1.2, 0.4, -0.55], 6.2, 4.4, 0.55, ["#2b362b", "#3a473a"]),
    { corners: ring([1.2, 0.4, 0], 6.2, 4.4), fill: ["#38442f", "#445042"] },
  ] },
  { id: "rock-left", faces: [rock([-3.9, -1.7, -0.05], 1.1, 0.9, 0.6)] },
  { id: "rock-right", faces: [rock([5.6, -1.9, -0.1], 0.9, 0.7, 0.5)] },
  { id: "tower", faces: [cylinder([0, 0, 3], 0.78, 0.78, 3, ["#b5bbbb", "#d2d6d3", "#8e8a82"])] },
  { id: "gallery", faces: [cylinder([0, 0, 6.05], 1.12, 1.12, 0.1, ["#813429", "#5c2119"])] },
  { id: "lantern", faces: [cylinder([0, 0, 6.6], 0.56, 0.56, 0.5, ["#f3c268", "#ffe58c", "#e9b65c"])] },
  { id: "roof", faces: [cone([0, 0, 7.5], 0.86, 0.86, 0.45, ["#96392f", "#7d2b20"])] },
  { id: "house", faces: [
    { corners: [[1.55, -0.5, 0], [4.25, -0.5, 0], [4.25, -0.5, 1.5], [1.55, -0.5, 1.5]], fill: ["#b4b6b3", "#aaaca8"] },
    { corners: [[1.55, -0.5, 0], [1.55, 1.5, 0], [1.55, 1.5, 1.5], [1.55, -0.5, 1.5]], fill: ["#989a97", "#a5a6a2"] },
    { corners: [[1.55, -0.5, 1.5], [4.25, -0.5, 1.5], [4.25, 1.5, 1.5], [1.55, 1.5, 1.5]], fill: ["#c8cac6", "#bfc1bd"] },
  ] },
  { id: "house-roof", faces: [cone([2.9, 0.5, 1.95], 1.8, 1.8, 0.45, ["#7a3129", "#451712"])] },
];

/**
 * `apart` moves each part away from where it belongs. Anything below `floor`
 * is held there, which crops the ground to the bottom of the viewport.
 */
export function lighthouse(view: Rect, apart: Record<string, Vector> = {}, floor = Infinity): Paint[] {
  return solids.flatMap(({ id, faces }) => faces.map(({ corners, fill, angle = 0 }, i) => {
    const offset = apart[id] ?? [0, 0, 0];
    const points = outline(corners.map(corner => project(add(corner, offset), view)))
      .map(([x, y]): Point => [x, Math.min(y, floor)]);
    return polygon(points, { gradient: { type: "linear", angle, colors: fill }, magicId: `${id}-${i}` });
  }));
}

/** The far edge of the sea plane, as a line across the view. */
export function horizon(view: Rect): Point[] {
  const a = project([-40, 40, -1.1], view), b = project([40, 40, -1.1], view);
  const at = (x: number): Point => [x, a[1] + (b[1] - a[1]) * (x - a[0]) / (b[0] - a[0])];
  return [at(view.x), at(view.x + view.width)];
}
