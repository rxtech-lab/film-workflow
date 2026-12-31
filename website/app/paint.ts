import type { Layer } from "@motionswift/wasm";

export const width = 1280;
export const height = 720;

export type Paint = Omit<Layer, "id" | "name" | "from" | "duration" | "expressions">;
export type Point = [x: number, y: number];
export type Rect = { x: number; y: number; width: number; height: number };

/** How this visitor sees the film: `tall` diagrams fit the middle of a portrait screen. */
export interface Look { tall: boolean; font: string; translate?: (key: string) => string }

export const ink = "#f6f1ea", quiet = "#a29c94", hairline = "#5f5952", accent = "#ffb020", black = "#0a0a0a";

export const turn = 2 * Math.PI;

/** A filled shape. Coordinates are relative to its bounding box, so gradients follow it. */
export function polygon(points: Point[], style: Partial<Paint>): Paint {
  const xs = points.map(p => p[0]), ys = points.map(p => p[1]);
  const x = Math.min(...xs), y = Math.min(...ys);
  return {
    kind: "shape", x, y, width: Math.max(...xs) - x, height: Math.max(...ys) - y,
    points: points.map(([px, py]) => [px - x, py - y]), ...style,
  };
}

export function text(value: string, x: number, y: number, size: number, look: Look, style: Partial<Paint> & { weight?: number } = {}): Paint {
  const { weight = 500, ...rest } = style;
  return { kind: "text", text: look.translate?.(value) ?? value, x, y, fontSize: size, font: `${weight} ${size}px ${look.font}`, color: ink, ...rest };
}

/** A film still in a frame. The shared name lets magic move carry it between diagrams. */
export function still(shot: string, frame: Rect, style: Partial<Paint> = {}): Paint {
  return { kind: "image", src: `/videos/${shot}.webp`, fit: "cover", radius: 6, magicId: `still-${shot}`, ...frame, ...style };
}

/** A point on an S-curve that leaves and arrives along `axis`. */
function along([x0, y0]: Point, [x1, y1]: Point, axis: "x" | "y", t: number): Point {
  const ease = t * t * (3 - 2 * t), straight = 1.5 * t * (1 - t) + t ** 3;
  return axis === "x"
    ? [x0 + (x1 - x0) * straight, y0 + (y1 - y0) * ease]
    : [x0 + (x1 - x0) * ease, y0 + (y1 - y0) * straight];
}

export function curve(from: Point, to: Point, axis: "x" | "y", style: Partial<Paint> = {}, weight = 1.6): Paint {
  const count = 18;
  const line = Array.from({ length: count + 1 }, (_, i) => along(from, to, axis, i / count));
  const side = (sign: number) => line.map(([x, y], i): Point => {
    const [ax, ay] = line[Math.max(0, i - 1)], [bx, by] = line[Math.min(count, i + 1)];
    const length = Math.hypot(bx - ax, by - ay) || 1;
    return [x - sign * (by - ay) / length * weight / 2, y + sign * (bx - ax) / length * weight / 2];
  });
  return polygon([...side(1), ...side(-1).reverse()], { color: hairline, ...style });
}

/** Signals travelling along a curve, evenly spaced and seamless over one loop. */
export function pulses(from: Point, to: Point, axis: "x" | "y", phase: number, shift = 0): Paint[] {
  return [0, 0.5].map(offset => {
    const t = (offset + shift + phase * 2) % 1;
    const [x, y] = along(from, to, axis, t);
    return {
      kind: "shape", x: x - 3.5, y: y - 3.5, width: 7, height: 7, radius: 3.5, color: accent,
      opacity: 0.999 * Math.sin(Math.PI * t),
    };
  });
}

export function line(from: Point, to: Point, style: Partial<Paint> = {}, weight = 1.6): Paint {
  return curve(from, to, Math.abs(to[0] - from[0]) > Math.abs(to[1] - from[1]) ? "x" : "y", style, weight);
}
