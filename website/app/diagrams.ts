import { framed } from "./footage";
import { horizon, lighthouse, project } from "./model";
import {
  accent, curve, height, hairline, ink, line, polygon, pulses, quiet, still, text, turn,
  type Look, type Paint, type Point, type Rect,
} from "./paint";

/** The storyboard, as it appears in the app's own screenshots. */
const board = [
  { shot: "coast", name: "Last Light", method: "Generate", seconds: 4 },
  { shot: "shore", name: "Black Sand", method: "Generate", seconds: 3 },
  { shot: "road", name: "The Pass", method: "Video", seconds: 5 },
  { shot: "rain", name: "Rainfall", method: "Video", seconds: 3 },
  { shot: "lighthouse", name: "Beacon", method: "Generate", seconds: 5 },
];
const number = (i: number) => `0${i + 1}`;

/** Approved designs, and the scenes that use them. */
const designs = [
  { file: "traveler", name: "The traveler", kind: "Character", scenes: [0, 1, 3] },
  { file: "coastline", name: "Black sand coast", kind: "Background", scenes: [1, 4] },
  { file: "sedan", name: "Ivory sedan", kind: "Item", scenes: [2, 3] },
];

/** Pictures go on top of the labels, the first shot highest, so they pass over them on the move. */
const pictures = (frame: (i: number) => Rect, style?: (i: number) => Partial<Paint>) =>
  board.map(({ shot }, i) => shot === "coast" ? framed(shot, frame(i), style?.(i)) : [still(shot, frame(i), style?.(i))]).reverse().flat();

export function plan(look: Look): Paint[] {
  const { tall } = look;
  const size = tall ? 112 : 128;
  const source = (i: number): Rect => ({ x: tall ? 414 : 150, y: (tall ? 88 : 62) + i * (tall ? 206 : 208), width: size, height: size });
  const card = (i: number): Rect => tall
    ? { x: 686, y: 22 + i * 138, width: 190, height: 107 }
    : { x: 800, y: 34 + i * 134, width: 206, height: 116 };
  return [
    ...designs.flatMap(({ scenes }, i) => scenes.map(scene => {
      const a = source(i), b = card(scene);
      return curve([a.x + a.width, a.y + a.height / 2], [b.x, b.y + b.height / 2], "x");
    })),
    ...designs.flatMap(({ file, name, kind }, i): Paint[] => {
      const { x, y } = source(i);
      return [
        { kind: "image", src: `/images/${file}.webp`, x, y, width: size, height: size, radius: size / 2 },
        text(name, x + size / 2, y + size + 8, tall ? 17 : 19, look, { align: "center", weight: 600 }),
        text(kind, x + size / 2, y + size + (tall ? 29 : 32), tall ? 15 : 16, look, { align: "center", color: quiet }),
      ];
    }),
    ...board.flatMap(({ name }, i): Paint[] => {
      const frame = card(i);
      const label: Point = tall ? [frame.x, frame.y + frame.height + 4] : [frame.x + frame.width + 20, frame.y + 34];
      return [
        text(tall ? `${number(i)}  ${look.translate?.(name) ?? name}` : name, ...label, tall ? 16 : 21, look, { weight: 600, magicId: `name-${i}` }),
        ...tall ? [] : [text(`${look.translate?.("Scene") ?? "Scene"} ${number(i)}`, label[0], label[1] + 27, 16, look, { color: quiet, magicId: `note-${i}` })],
      ];
    }),
    ...pictures(card),
  ];
}

/** Lines up with the Scenes tab in storyboard.webp. */
export function cards(look: Look): Paint[] {
  const card = (i: number): Rect => ({ x: 17.4 + (i % 3) * 320.6, y: i < 3 ? 130.3 : 396.3, width: 302.6, height: 149.6 });
  const labels = board.flatMap(({ name, method }, i): Paint[] => {
    const { x, y } = card(i);
    return [
      text(name, x + 8, y + 160, 20, look, { weight: 600, magicId: `name-${i}` }),
      text(method, x + 8, y + 186, 16, look, { color: quiet, magicId: `note-${i}` }),
    ];
  });
  return [...labels, ...pictures(card)];
}

export function strip(look: Look, phase: number): Paint[] {
  const { tall } = look;
  const total = board.reduce((sum, { seconds }) => sum + seconds, 0);
  const now = phase * total;
  const start = tall ? 42 : 64, scale = (tall ? 636 : 1152) / total;
  const starts = board.map((_, i) => board.slice(0, i).reduce((sum, { seconds }) => sum + seconds, 0));
  const clip = (i: number): Rect => {
    const at = start + starts[i] * scale, length = board[i].seconds * scale - 6;
    return tall ? { x: 444, y: at, width: 262, height: length } : { x: at, y: 214, width: length, height: 232 };
  };
  const showing = (i: number) => now >= starts[i] && now < starts[i] + board[i].seconds;
  const labels = board.flatMap(({ name, seconds }, i): Paint[] => {
    const { x, y, height } = clip(i);
    const label: Point = tall ? [724, y + height / 2 - 22] : [x + 2, y + height + 14];
    return [
      text(name, ...label, tall ? 19 : 20, look, { weight: 600, magicId: `name-${i}` }),
      text(`${seconds} s`, label[0], label[1] + 26, 17, look, { color: quiet, magicId: `note-${i}` }),
    ];
  });
  const ticks = Array.from({ length: total + 1 }, (_, second): Paint[] => {
    const at = start + second * scale - (second === total ? 6 : 0), long = second % 5 === 0;
    const size = long ? 14 : 7;
    const mark = tall ? line([432 - size, at], [432, at]) : line([at, 198 - size], [at, 198]);
    if (!long || second === total) return [mark];
    return [mark, tall
      ? text(`${second}`, 410, at - 9, 15, look, { color: quiet, align: "right" })
      : text(`${second} s`, at + 6, 168, 15, look, { color: quiet })];
  }).flat();
  const head = start + phase * (total * scale - 6);
  return [
    ...ticks, ...labels, ...pictures(clip, i => ({ opacity: showing(i) ? 1 : 0.62 })),
    tall ? line([424, head], [716, head], { color: accent }, 3) : line([head, 188], [head, 456], { color: accent }, 3),
  ];
}

/** Where three.webp shows the camera view. */
const viewport: Rect = { x: 445.3, y: 78.6, width: 522.9, height: 294 };
const camera = "Camera", lamp = "Beacon Light";

function backdrop(view: Rect): Paint[] {
  const { x, y, width, height } = view, floor = y + height;
  const [left, right] = horizon(view);
  return [
    polygon([[x, y], [x + width, y], [x + width, floor], [x, floor]], { color: "#1d2128", magicId: "sky" }),
    polygon([left, right, [x + width, floor], [x, floor]], {
      gradient: { type: "linear", angle: 90, colors: ["#1d3747", "#264558"] }, magicId: "sea",
    }),
  ];
}

/** The set, taken apart into the primitives it is built from. */
export function parts(look: Look): Paint[] {
  const { tall } = look;
  const view: Rect = tall ? { x: 322, y: 200, width: 640, height: 360 } : { x: 228, y: 118, width: 840, height: 472.5 };
  const label = (value: string, note: string, at: [number, number, number], reach: number): Paint[] => {
    const from = project(at, view), to: Point = [from[0] + reach, from[1]];
    const align = reach > 0 ? "left" : "right", x = to[0] + (reach > 0 ? 12 : -12);
    return [
      line(from, to),
      text(value, x, to[1] - (tall ? 19 : 22), tall ? 18 : 21, look, { align, weight: 600 }),
      text(note, x, to[1] + 3, tall ? 14 : 16, look, { align, color: quiet }),
    ];
  };
  const side = tall ? 0.6 : 1;
  return [
    // The view it is about to be framed by moves with it, unseen until then.
    ...backdrop(view).map(layer => ({ ...layer, opacity: 0 })),
    ...lighthouse(view, {
      ground: [0, 0, -1.1], "rock-left": [-0.6, 0, -0.8], "rock-right": [0.6, 0, -0.8],
      gallery: [0, 0, 0.5], lantern: [0, 0, 1.15], roof: [0, 0, 1.9],
      house: [1.6 * side, 0, 0.5], "house-roof": [1.6 * side, 0, 1.6],
    }),
    ...label("Cone", "Roof", [0.62, 0, 9.25], tall ? 40 : 90),
    ...label("Light", lamp, [-0.6, 0, 7.75], tall ? -36 : -90),
    ...label("Cylinder", "Tower", [-0.82, 0, 3.6], tall ? -36 : -90),
    ...label("Cube", "House", [tall ? 5.3 : 5.95, 0, 1.4], tall ? 14 : 70),
    ...tall ? [] : label("Sphere", "Rocks", [-5.6, -1.7, -0.9], -70),
  ];
}

/** The set assembled in the camera view, over its keyframes. Lines up with three.webp. */
export function model(look: Look): Paint[] {
  const track = (top: number, color: string, name: string, keys: number[]): Paint[] => [
    polygon([[160.9, top], [1000, top], [1000, top + 25], [160.9, top + 25]], { color }),
    text(name, 36, top + 3, 15, look, { color: ink }),
    ...keys.map(key => polygon([[key - 6, top + 12.5], [key, top + 6.5], [key + 6, top + 12.5], [key, top + 18.5]], { color: ink })),
  ];
  return [
    ...backdrop(viewport),
    ...lighthouse(viewport, {}, viewport.y + viewport.height),
    ...track(512, "#1f436a", camera, [173.4, 987.4]),
    ...track(541, "#392d22", lamp, [173.4, 507.7, 781.7, 987.4]),
    line([508, 489], [508, height], { color: accent }, 2),
    // Invisible until the next move, when it grows into the finished shot.
    ...framed("lighthouse", viewport, { opacity: 0, radius: 0 }),
  ];
}

/** Monitors in broadcast.webp. */
const preview: Rect = { x: 114.7, y: 118.9, width: 420, height: 236.2 };
const program: Rect = { x: 745.1, y: 118.9, width: 420, height: 236.2 };

function monitor(id: string, frame: Rect, stroke: string): Paint {
  return { kind: "shape", ...frame, radius: 7, stroke, strokeWidth: 1.6, magicId: id };
}

/** The lower third, pinned to the same spot of whichever monitor it is on. */
function lowerThird({ x, y, width }: Rect, look: Look): Paint[] {
  const s = width / program.width;
  return [
    { kind: "shape", x: x + 24.6 * s, y: y + 177.3 * s, width: 184.8 * s, height: 38.8 * s, radius: 4 * s, color: "#0b1026", opacity: 0.86, magicId: "lower-third" },
    { kind: "shape", x: x + 32 * s, y: y + 187 * s, width: 2 * s, height: 20 * s, radius: 1, color: "#7fd6cf", opacity: 0.99, magicId: "lower-third-bar" },
    text("Northbound", x + 41.5 * s, y + 186 * s, 17 * s, look, { weight: 700, magicId: "lower-third-text" }),
  ];
}

/** What the Program monitor adds to the shot on it: a lower third, an outline, and a label. */
function dressing(frame: Rect, look: Look, light: string, label: Point, blink = 0.99): Paint[] {
  return [
    ...lowerThird(frame, look),
    monitor("program", frame, light),
    { kind: "shape", x: label[0], y: label[1] + 7, width: 9, height: 9, radius: 4.5, color: light, opacity: blink, magicId: "program-dot" },
    text("Program", label[0] + 17, label[1], 18, look, { weight: 600, magicId: "program-label" }),
  ];
}

/** The same dressing around the full-frame shot, unseen, so it travels with the picture. */
export function programFrame(look: Look): Paint[] {
  return dressing({ x: 0, y: 0, width: 1280, height: 720 }, look, accent, [0, -60])
    .map(layer => ({ ...layer, opacity: 0 }));
}

/** What goes into a show, and where it comes out. */
export function flow(look: Look, phase: number): Paint[] {
  const { tall } = look, axis = tall ? "y" : "x";
  const sources = ["Webcam", "Display", "Video", "Microphone"], shots = ["coast", "road", "rain"];
  const outputs = ["YouTube", "Twitch", "Custom RTMP", "Recording"];
  const source = (i: number): Rect => tall
    ? { x: 396 + i * 126, y: 34, width: 110, height: 62 }
    : { x: 66, y: 60 + i * 154, width: 188, height: 106 };
  const output = (i: number): Rect => tall
    ? { x: 396 + i * 126, y: 628, width: 110, height: 50 }
    : { x: 1010, y: 171 + i * 108, width: 204, height: 54 };
  const onAir: Rect = tall ? { x: 410, y: 246, width: 460, height: 258.7 } : { x: 408, y: 230, width: 462, height: 259.8 };
  const into = (i: number): [Point, Point] => {
    const a = source(i);
    return tall
      ? [[a.x + a.width / 2, a.y + a.height + 28], [onAir.x + onAir.width / 2 + (i - 1.5) * 26, onAir.y]]
      : [[a.x + a.width, a.y + a.height / 2], [onAir.x, onAir.y + onAir.height / 2 + (i - 1.5) * 22]];
  };
  const outOf = (i: number): [Point, Point] => {
    const b = output(i);
    return tall
      ? [[onAir.x + onAir.width / 2 + (i - 1.5) * 26, onAir.y + onAir.height], [b.x + b.width / 2, b.y]]
      : [[onAir.x + onAir.width, onAir.y + onAir.height / 2 + (i - 1.5) * 22], [b.x, b.y + b.height / 2]];
  };
  const wires = [0, 1, 2, 3].flatMap(i => [into(i), outOf(i)]);
  const mic = source(3);
  const bars = tall ? 13 : 19;
  return [
    ...wires.map(([a, b]) => curve(a, b, axis)),
    ...wires.flatMap(([a, b], i) => pulses(a, b, axis, phase, i * 0.37 % 1)),
    ...sources.flatMap((name, i): Paint[] => {
      const frame = source(i);
      return [
        shots[i] ? still(shots[i], frame) : { kind: "shape", ...frame, radius: 6, color: "#1f1d1b", stroke: "#1f1d1b" },
        text(name, frame.x + (tall ? frame.width / 2 : 1), frame.y + frame.height + 6, tall ? 15 : 17, look, { weight: 600, align: tall ? "center" : "left" }),
      ];
    }),
    ...Array.from({ length: bars }, (_, i): Paint => {
      const swell = Math.sin(Math.PI * (i + 1) / (bars + 1));
      const size = mic.height * (0.1 + 0.56 * swell * Math.abs(Math.sin(i * 1.9 + turn * phase * (2 + i % 3))));
      return {
        kind: "shape", x: mic.x + mic.width * (i + 1) / (bars + 1) - 1.75, y: mic.y + (mic.height - size) / 2,
        width: 3.5, height: size, radius: 1.75, color: ink, opacity: 0.9,
      };
    }),
    ...outputs.flatMap((name, i): Paint[] => {
      const frame = output(i);
      return [
        { kind: "shape", ...frame, radius: 6, color: "#1f1d1b", stroke: hairline, strokeWidth: 1.4 },
        text(name, frame.x + frame.width / 2, frame.y + frame.height / 2 - (tall ? 9 : 11.5), tall ? 15 : 19, look, { weight: 600, align: "center" }),
      ];
    }),
    { ...monitor("preview", source(1), "#2f5fc4"), opacity: 0 },
    ...framed("lighthouse", onAir, { radius: 7 }),
    ...dressing(onAir, look, accent, [onAir.x + 1, onAir.y - 31], 0.6 + 0.39 * Math.cos(turn * phase * 2)),
  ];
}

/** Lines up with the monitors in broadcast.webp. */
export function desk(look: Look): Paint[] {
  return [
    still("road", preview, { radius: 7 }),
    still("rain", { x: 135.8, y: 135.3, width: 113.4, height: 64 }, { radius: 0 }),
    monitor("preview", preview, "#2f5fc4"),
    { kind: "shape", x: 18, y: 99, width: 9, height: 9, radius: 4.5, color: "#3b7cff", opacity: 0.99 },
    text("Preview", 35, 92, 18, look, { weight: 600 }),
    ...framed("lighthouse", program, { radius: 7 }),
    ...dressing(program, look, "#5fcf64", [look.tall ? program.x + 1 : 647.8, look.tall ? 88 : 92]),
  ];
}

