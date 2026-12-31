import type { Layer } from "@motionswift/wasm";

/** Shared pieces for the pictures MotionSwift draws over the film. */
export type Point = readonly [x: number, y: number];
export type Rgb = readonly [red: number, green: number, blue: number];
export type Paint = Omit<Layer, "id" | "name" | "from" | "duration" | "expressions">;
export interface Box { x: number; y: number; width: number; height: number }

export const turn = 2 * Math.PI;
export const clamp = (value: number, low = 0, high = 1) => Math.min(high, Math.max(low, value));
export const mix = (a: number, b: number, t: number) => a + (b - a) * t;
/** 0 before `from`, 1 after `to`, easing in between. */
export function ramp(at: number, from: number, to: number) {
  const x = clamp((at - from) / (to - from));
  return x * x * (3 - 2 * x);
}
/** A stable pseudo-random number in [0, 1), so every visitor sees the same film. */
export function scatter(index: number, salt: number) {
  const value = Math.sin(index * 127.1 + salt * 311.7) * 43758.5453;
  return value - Math.floor(value);
}

export const hex = (value: string): Rgb => [1, 3, 5].map(i => Number.parseInt(value.slice(i, i + 2), 16)) as unknown as Rgb;
export const blend = (a: Rgb, b: Rgb, t: number): Rgb => [mix(a[0], b[0], t), mix(a[1], b[1], t), mix(a[2], b[2], t)];
export const css = (color: Rgb) => `rgb(${color.map(Math.round).join(",")})`;
export const ink = hex("#f6f1ea"), quiet = hex("#b5aea5"), accent = hex("#ffb020"), black = hex("#0a0a0a"), teal = hex("#4fa8a4");

/** The canvas, the part of it clear of the bar and the titles, and how to set type on it. */
export interface Stage {
  /** Canvas size, and canvas pixels per CSS pixel. */
  width: number;
  height: number;
  scale: number;
  region: Box;
  tall: boolean;
  font: string;
  translate: (key: string) => string;
  caption: { words: string[]; spaced: boolean };
}

/** The whole canvas. */
export const whole = ({ width, height }: Stage): Box => ({ x: 0, y: 0, width, height });
export const corners = ({ x, y, width, height }: Box): Point[] => [[x, y], [x + width, y], [x + width, y + height], [x, y + height]];

/** A filled outline. Rectangles are drawn this way too: a plain one makes the renderer flush its canvas. */
export function polygon(points: readonly Point[], style: Partial<Paint>): Paint {
  const xs = points.map(([x]) => x), ys = points.map(([, y]) => y), x = Math.min(...xs), y = Math.min(...ys);
  return { kind: "shape", x, y, width: Math.max(...xs) - x, height: Math.max(...ys) - y, points: points.map(([px, py]) => [px - x, py - y]), ...style };
}

/** Sets type. `size` is in CSS pixels, so labels stay readable on every screen. */
export function label(stage: Stage, value: string, [x, y]: Point, size: number, style: Partial<Paint> & { weight?: number } = {}): Paint {
  const { weight = 600, ...rest } = style, px = Math.round(size * stage.scale * 10) / 10;
  return { kind: "text", text: stage.translate(value), x, y, fontSize: px, font: `${weight} ${px}px ${stage.font}`, color: css(ink), ...rest };
}

/** A line with an even width, as MotionSwift shapes are filled. */
export function ribbon(points: readonly Point[], width: number, style: Partial<Paint>): Paint {
  const side = (sign: number) => points.map(([x, y], i): Point => {
    const [ax, ay] = points[Math.max(0, i - 1)], [bx, by] = points[Math.min(points.length - 1, i + 1)];
    const length = Math.hypot(bx - ax, by - ay) || 1;
    return [x - sign * (by - ay) / length * width / 2, y + sign * (bx - ax) / length * width / 2];
  });
  return polygon([...side(1), ...side(-1).reverse()], style);
}

export function disc([x, y]: Point, radius: number, color: Rgb, opacity = 1): Paint {
  return polygon(Array.from({ length: 20 }, (_, i): Point => [x + radius * Math.cos(i / 20 * turn), y + radius * Math.sin(i / 20 * turn)]), { color: css(color), opacity });
}
