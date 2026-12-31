import { acts, frameAt, type Shot } from "./cues";
import {
  accent, black, blend, clamp, corners, css, disc, hex, ink, label, mix, polygon, quiet, ramp, ribbon, scatter, teal, turn, whole,
  type Box, type Paint, type Point, type Stage,
} from "./stage";
import type { Cut } from "./world";
import { spots } from "./world/poses";

/**
 * The movie. One traveler drives north to a lighthouse, and each part of making the film
 * happens to that journey. The pictures are three.js scenes from ./world, drawn live; words,
 * waveforms, wires and frames are drawn over them here with MotionSwift. `at` is the scroll
 * position and `t` a clock that keeps the world moving. Everything follows from those two.
 */

export const reel = [
  { shot: "coast", name: "Last Light", seconds: 4 }, { shot: "shore", name: "Black Sand", seconds: 3 }, { shot: "road", name: "The Pass", seconds: 5 },
  { shot: "rain", name: "Rainfall", seconds: 4 }, { shot: "beacon", name: "Beacon", seconds: 5 },
] as const satisfies readonly { shot: Shot; name: string; seconds: number }[];
const cast = [["traveler", "The traveler", "Character"], ["coastline", "Black sand coast", "Background"], ["sedan", "Ivory sedan", "Item"]] as const;

/** One shot at one moment, and where the things in it are on the canvas. */
interface Take { shot: Shot; frame: number; spots: Record<string, Point> }
const find = (picture: Take, spot: string): Point | undefined => picture.spots[spot];

/** Type over footage gets a soft shadow of its own, so it reads on any picture. */
function note(stage: Stage, value: string, [x, y]: Point, size: number, style: Parameters<typeof label>[4] = {}): Paint[] {
  const off = Math.max(1, stage.scale);
  return [label(stage, value, [x + off * 0.6, y + off], size, { ...style, color: "#000000", opacity: (style.opacity ?? 1) * 0.6 }), label(stage, value, [x, y], size, style)];
}

// Storyboard, animatic, timeline

function boardNotes(stage: Stage, at: number, picture: Take): Paint[] {
  const { tall, scale } = stage, size = tall ? 12 : 15, painted: Paint[] = [];
  cast.forEach(([spot, name, kind], i) => {
    const shown = ramp(at, 1.35 + i * 0.22, 1.6 + i * 0.22) - ramp(at, 3.2, 3.4), place = find(picture, spot);
    if (shown <= 0 || !place) return;
    const [x, y] = place, rise = (1 - shown) * 8 * scale;
    painted.push(...note(stage, name, [x, y + rise], size, { align: "center", opacity: shown }), ...note(stage, kind, [x, y + rise + (tall ? 15 : 19) * scale], tall ? 11 : 13, { align: "center", weight: 500, color: css(quiet), opacity: shown }));
  });
  reel.forEach(({ name, seconds }, i) => {
    const place = find(picture, `clip${i}`), top = find(picture, `top${i}`);
    if (!place || !top) return;
    const [x, y] = place, board = ramp(at, 1.2 + i * 0.1, 1.45 + i * 0.1) - ramp(at, 3.3, 3.45), timed = ramp(at, 4 + i * 0.05, 4.2 + i * 0.05) - ramp(at, 4.68, 4.86);
    // On a phone the tiles are too close together for names.
    if (board > 0 && !tall) painted.push(...note(stage, name, [top[0], top[1] - 21 * scale], 14, { opacity: board }));
    if (timed > 0) painted.push(...note(stage, name, [x, y + 5 * scale], tall ? 11 : 15, { opacity: timed }), ...note(stage, `${seconds} s`, [x, y + (tall ? 19 : 25) * scale], tall ? 11 : 13, { weight: 500, color: css(quiet), opacity: timed }));
  });
  const ruled = ramp(at, 4, 4.25) - ramp(at, 5.1, 5.3);
  if (ruled > 0) for (const second of [0, 5, 10, 15, 20]) {
    const place = find(picture, `s${second}`);
    if (place) painted.push(...note(stage, `${second} s`, [place[0], place[1] - 20 * scale], tall ? 11 : 13, { align: "center", weight: 500, color: css(quiet), opacity: ruled }));
  }
  // The storm loses a second, and the gap closes behind it.
  const trimmed = ramp(at, 5.85, 6) - ramp(at, 6.75, 6.9), clip = find(picture, "clip3");
  if (trimmed > 0 && clip) {
    const left = 4 - ramp(picture.frame, 146, 154), wide = (tall ? 66 : 78) * scale, high = (tall ? 26 : 30) * scale, y = clip[1] - (tall ? 84 : 128) * scale;
    painted.push(
      polygon(corners({ x: clip[0], y, width: wide, height: high }), { color: css(accent), opacity: trimmed }),
      ribbon([[clip[0] + wide / 2, y + high], [clip[0] + wide / 2, y + high + 16 * scale]], 1.5 * scale, { color: css(accent), opacity: trimmed }),
      label(stage, `${left.toFixed(1)} s`, [clip[0] + wide / 2, y + (tall ? 5 : 6) * scale], tall ? 13 : 15, { align: "center", weight: 700, color: "#1a1204", opacity: trimmed }),
    );
  }
  return painted;
}

// Over the places

/** Words of the caption, lighting up as they are spoken. */
function caption(stage: Stage, at: number): Paint[] {
  const { region, scale, caption: { words, spaced } } = stage, shown = ramp(at, 7.95, 8.1) - ramp(at, 8.85, 8.95);
  if (shown <= 0) return [];
  const spoken = clamp((at - 8.05) / 0.6);
  // CJK glyphs fill an em. Leave only a hairline between their progress bars.
  const gapEm = spaced ? 0.34 : 0.06, glyphEm = spaced ? 0.56 : 1;
  const lengthEm = words.join("").length * glyphEm + (words.length - 1) * gapEm;
  const size = Math.min(Math.max(24, region.height / scale * 0.055), region.width / scale * 0.94 / (lengthEm + 1.1));
  const gap = size * gapEm * scale, long = lengthEm * size * scale, left = region.x + (region.width - long) / 2;
  const base = region.y + region.height * 0.8, pad = size * 0.55 * scale, painted: Paint[] = [
    polygon(corners({ x: left - pad, y: base - pad * 0.55, width: long + 2 * pad, height: size * scale * 1.2 + pad * 1.1 }), { color: css(hex("#0a0d0f")), opacity: 0.74 * shown }),
  ];
  // Each word sits over its place in time.
  let x = left;
  words.forEach((word, i) => {
    const wide = word.length * glyphEm * size * scale, p = clamp(spoken * words.length - i), rail = base + size * scale * 1.2 + pad * 1.35;
    painted.push(
      label(stage, word, [x + wide / 2, base], size, { align: "center", weight: 700, maxWidth: wide, color: css(blend(quiet, hex("#ffffff"), ramp(p, 0, 0.3))), opacity: shown }),
      polygon(corners({ x, y: rail, width: wide, height: 4 * scale }), { color: css(hex("#ffffff")), opacity: 0.28 * shown }),
      ...p > 0 ? [polygon(corners({ x, y: rail, width: wide * p, height: 4 * scale }), { color: css(accent), opacity: shown })] : [],
    );
    x += wide + gap;
  });
  return painted;
}

/** The assistant holds on the road: its clip grows, and the rest make room. */
function holding(stage: Stage, at: number): Paint[] {
  const shown = ramp(at, 9.3, 9.45) - ramp(at, 10.05, 10.2);
  if (shown <= 0) return [];
  const { region, scale } = stage, grown = ramp(at, 9.55, 9.95), wide = Math.min(region.width * 0.82, 640 * scale), high = 34 * scale;
  const x0 = region.x + (region.width - wide) / 2, y = region.y + region.height * 0.09, unitWide = wide / 13, long = 3.5 + 3 * grown;
  const clip = (from: number, length: number, on: boolean): Paint => {
    const x = x0 + from * unitWide, w = Math.min(length, 13 - from) * unitWide - 3 * scale;
    return polygon(corners({ x, y, width: Math.max(1, w), height: high }), { color: css(on ? accent : hex("#0d0d10")), opacity: (on ? 0.95 : 0.55) * shown });
  };
  const seconds = `${long.toFixed(1)} s`;
  return [
    clip(0, 3, false), clip(3, long, true), clip(3 + long, 3, false), clip(6 + long, 5, false),
    ...long * unitWide > 120 * scale ? [label(stage, "The Pass", [x0 + 3 * unitWide + 10 * scale, y + 9 * scale], 13, { color: "#1a1204", weight: 700, opacity: shown })] : [],
    label(stage, seconds, [x0 + (3 + long) * unitWide - 13 * scale, y + 9 * scale], 13, { color: "#1a1204", align: "right", opacity: shown }),
  ];
}

/** Five low strings, strung across the sky. */
function strings(stage: Stage, at: number, t: number): Paint[] {
  const shown = ramp(at, 10.12, 10.35) - ramp(at, 10.9, 11.05);
  if (shown <= 0) return [];
  const { region, scale } = stage, drawn = ramp(at, 10.12, 10.55);
  return Array.from({ length: 5 }, (_, i) => {
    const y = region.y + region.height * (0.13 + i * 0.062), points = Array.from({ length: 73 }, (_, k): Point => {
      const p = k / 72 * drawn, bow = Math.sin(Math.PI * p), swing = Math.sin(turn * p * (2 + i) + t * (1.6 + i * 0.35)) * 0.6 + Math.sin(turn * p * (5 + i) - t * 2.6) * 0.3;
      return [region.x + region.width * p, y + bow * swing * region.height * 0.034];
    });
    return ribbon(points, (2.6 - i * 0.3) * scale, { color: css(blend(accent, hex("#ffe2ae"), i / 6)), opacity: shown * (0.95 - i * 0.13) });
  });
}

/** Her voice, as she says it. */
function voice(stage: Stage, at: number, t: number): Paint[] {
  const shown = ramp(at, 11.2, 11.35) - ramp(at, 11.95, 12.05);
  if (shown <= 0) return [];
  const { region, scale, tall } = stage, count = tall ? 44 : 84, wide = Math.min(region.width * 0.86, 760 * scale), step = wide / count, spoken = clamp((at - 11.25) / 0.65);
  return Array.from({ length: count }, (_, i) => {
    const p = i / count, phrase = Math.max(0, Math.sin(p * 21 + 0.5)) ** 0.4 * Math.sin(Math.PI * p) ** 0.4, live = 0.8 + 0.2 * Math.sin(t * 11 + i * 1.7);
    const high = Math.max(2.5 * scale, phrase * (0.35 + 0.65 * scatter(i, 95)) * live * region.height * 0.15), x = region.x + (region.width - wide) / 2 + i * step;
    return polygon(corners({ x, y: region.y + region.height * 0.16 - high / 2, width: step * 0.5, height: high }), { color: css(p <= spoken ? accent : ink), opacity: shown * (p <= spoken ? 1 : 0.4) });
  });
}

// Sound, set, export

function soundNotes(stage: Stage, at: number): Paint[] {
  const { region, scale } = stage, shown = ramp(at, 12.4, 12.6) - ramp(at, 13.2, 13.38);
  if (shown <= 0) return [];
  return ["Dialogue", "Music", "Ambience"].flatMap((name, i) => {
    const y = region.y + (24 + i * 25) * scale, x = region.x + region.width - (stage.tall ? 120 : 150) * scale;
    return [disc([x, y + 9 * scale], 5 * scale, [ink, accent, teal][i], shown), ...note(stage, name, [x + 14 * scale, y], 15, { opacity: shown })];
  });
}

/** What each part of the set is made from. */
function partNames(stage: Stage, at: number, picture: Take): Paint[] {
  const { scale, tall, region } = stage, reach = (tall ? 20 : 60) * scale;
  return ([["roof", "Cone", "Roof", 1, 6], ["lantern", "Light", "Beacon Light", -1, 5.2], ["tower", "Cylinder", "Tower", -1, 2], ["house", "Cube", "House", 1, 3]] as const).flatMap(([spot, name, use, side, order]): Paint[] => {
    // Each name follows its part down, once the part has landed.
    const landed = 13.4 + 1.8 * (0.2 + order * 0.095), shown = ramp(at, landed, landed + 0.15) - ramp(at, 15.6, 15.8), place = find(picture, spot);
    if (shown <= 0 || !place) return [];
    const [x, y] = place, from = x + side * region.width * (tall ? 1.6 : 1) * (spot === "house" ? 0.075 : 0.034), to = from + side * reach, align = side > 0 ? "left" : "right";
    return [
      ribbon([[from, y], [mix(from, to, shown), y]], 1.4 * scale, { color: css(quiet), opacity: shown }),
      ...note(stage, name, [to + side * 9 * scale, y - 17 * scale], tall ? 13 : 16, { align, opacity: shown }),
      ...note(stage, use, [to + side * 9 * scale, y + 3 * scale], tall ? 11 : 13, { align, weight: 500, color: css(quiet), opacity: shown }),
    ];
  });
}

/** The picture is measured out, up to 3840 by 2160. */
function measured(stage: Stage, at: number): Paint[] {
  const { region, scale, tall } = stage;
  const shown = ramp(at, 17.2, 17.4) - ramp(at, 18.55, 18.75);
  if (shown <= 0) return [];
  const grown = ramp(at, 17.4, 18.15), across = Math.round(mix(1280, 3840, grown) / 16) * 16, size = across / 3840;
  const inset = 26 * scale, width = Math.min(region.width - 2 * inset, (region.height - 2 * inset) * (tall ? 0.8 : 2.3)) * size, height = Math.min(width / (tall ? 0.75 : 16 / 9), region.height - 2 * inset);
  const middle: Point = [region.x + region.width / 2, region.y + region.height / 2], frame: Box = { x: middle[0] - width / 2, y: middle[1] - height / 2, width, height };
  const [tl, tr, br, bl] = corners(frame), outer = corners(whole(stage)), shade: Partial<Paint> = { color: css(black), opacity: 0.62 * shown };
  const arm = Math.min(34 * scale, width * 0.14), corner = (p: Point, dx: number, dy: number) =>
    ribbon([[p[0] + dx * arm, p[1]], p, [p[0], p[1] + dy * arm]].map(point => point as Point), 3 * scale, { color: css(ink), opacity: shown });
  const rendered = ramp(at, 17.5, 18.45), bar = Math.max(1, (width - 32 * scale) * rendered);
  return [
    polygon([outer[0], outer[1], tr, tl], shade), polygon([outer[1], outer[2], br, tr], shade), polygon([outer[2], outer[3], bl, br], shade), polygon([outer[3], outer[0], tl, bl], shade),
    corner(tl, 1, 1), corner(tr, -1, 1), corner(br, -1, -1), corner(bl, 1, -1),
    label(stage, `${across} × ${across * 9 / 16}`, [frame.x + 16 * scale, frame.y + 14 * scale], tall ? 15 : 18, { opacity: shown }),
    polygon(corners({ x: frame.x + 16 * scale, y: frame.y + height - 20 * scale, width: width - 32 * scale, height: 4 * scale }), { color: css(ink), opacity: 0.3 * shown }),
    polygon(corners({ x: frame.x + 16 * scale, y: frame.y + height - 20 * scale, width: bar, height: 4 * scale }), { color: css(accent), opacity: shown }),
  ];
}

// Live

const outputs = ["YouTube", "Twitch", "Custom RTMP", "Recording"];

function liveNotes(stage: Stage, at: number, t: number, picture: Take): Paint[] {
  const { tall, scale, region } = stage, wired = ramp(at, 19.6, 19.95) - ramp(at, 21.7, 21.95), painted: Paint[] = [];
  const [tl, tr, br, bl] = ["tl", "tr", "br", "bl"].map(spot => find(picture, spot)), preview = find(picture, "preview"), mic = find(picture, "mic");
  if (wired <= 0 || !tl || !tr || !br || !bl) return painted;
  painted.push(
    disc([tl[0] + 6 * scale, tl[1] - 13 * scale], 4.5 * scale, hex("#ff4b33"), wired * (0.65 + 0.35 * Math.cos(t * 4))),
    ...note(stage, "Program", [tl[0] + 17 * scale, tl[1] - 23 * scale], tall ? 13 : 15, { opacity: wired }),
  );
  if (preview && !tall) painted.push(...note(stage, "Preview", [preview[0], preview[1] - 23 * scale], 15, { opacity: wired }));
  if (mic && !tall) painted.push(...note(stage, "Microphone", [mic[0], mic[1] - 34 * scale], 13, { align: "center", opacity: wired * ramp(at, 19.75, 20) }));

  // The program goes out to every service at once.
  const wide = tall ? region.width * 0.42 : clamp(region.width * 0.105, 104 * scale, 150 * scale), high = (tall ? 30 : 36) * scale;
  outputs.forEach((name, i) => {
    const x = tall ? region.x + region.width * (i % 2 ? 0.53 : 0.05) : region.x + region.width - wide - 28 * scale;
    const y = tall ? region.y + region.height - (i > 1 ? 1 : 2) * (high + 8 * scale) - 4 * scale : region.y + region.height * (0.2 + i * 0.145), shown = ramp(wired, i * 0.12, 0.6 + i * 0.12);
    if (!tall) {
      const a: Point = [tr[0] + 4 * scale, mix(tr[1], br[1], 0.2 + i * 0.2)], b: Point = [x, y + high / 2];
      const along = (p: number): Point => [mix(a[0], b[0], p), mix(a[1], b[1], p * p * (3 - 2 * p))];
      painted.push(ribbon(Array.from({ length: 21 }, (_, k) => along(k / 20 * shown)), 1.6 * scale, { color: css(hex("#a37a30")), opacity: shown }));
      for (const offset of [0, 0.5]) {
        const p = (t * 0.55 + offset + i * 0.19) % 1;
        painted.push(disc(along(p), 3.2 * scale, accent, shown * Math.sin(Math.PI * p)));
      }
    }
    painted.push(polygon(corners({ x, y, width: wide, height: high }), { color: "#141210", stroke: "#6d655c", strokeWidth: 1.2 * scale, opacity: shown }),
      label(stage, name, [x + wide / 2, y + (tall ? 7 : 9) * scale], tall ? 12 : 14, { align: "center", opacity: shown, maxWidth: wide * 0.88 }));
  });

  // The director's lower third slides in over the shot.
  const slid = ramp(at, 20.3, 20.55) * wired, unit = (tr[0] - tl[0]) / 100;
  if (slid > 0) {
    const lift = (p: number, from: number): Point => [mix(bl[0], br[0], p), mix(bl[1], br[1], p) - unit * from], end = 0.05 + 0.4 * slid;
    painted.push(
      polygon([lift(0.05, 15), lift(end, 15), lift(end, 6), lift(0.05, 6)], { color: "#0b0d14", opacity: 0.86 * wired }),
      polygon([lift(0.05, 15), lift(0.06, 15), lift(0.06, 6), lift(0.05, 6)], { color: css(accent), opacity: wired }),
      ...slid > 0.8 ? [label(stage, "Northbound", [lift(0.08, 0)[0], lift(0.08, 13.1)[1]], unit * 4.6 / scale, { weight: 700, opacity: ramp(slid, 0.8, 1) * wired })] : [],
    );
  }
  return painted;
}

// The cut

/** The shots on screen: one, or two while the first gives way to the second. */
export function cutAt(at: number, tall: boolean): Cut {
  const fade = (from: number, to: number, under: Shot, over: Shot, wiped = false): Cut =>
    at <= from ? { under, mixed: 0 } : at >= to ? { under: over, mixed: 0 } : { under, over, mixed: wiped ? clamp((at - from) / (to - from)) : ramp(at, from, to), wiped };
  // A wide place matches its own picture on a screen in the room, so one can dissolve into the
  // other. Portrait shots are framed on their own, and the playhead wipes those instead.
  if (at < 1) return fade(acts.board, 0.7, "coast", "edit", tall);
  if (at < 8.5) return fade(acts.captions, 7.9, "edit", "shore", tall);
  if (at < 10) return fade(acts.road, 9.35, "shore", "road", true);
  if (at < 11.5) return { under: at < acts.rain ? "road" : "rain", mixed: 0 };
  if (at < 13) return fade(acts.sound, 12.12, "rain", "sound", tall);
  if (at < 15) return fade(acts.set, 13.52, "sound", "set");
  if (at < 18) return fade(acts.beacon, 16.95, "set", "beacon", true);
  if (at < 21) return fade(acts.live, 19.17, "beacon", "live", tall);
  return fade(acts.finale, 22.52, "live", "beacon", tall);
}

/** Everything drawn over the picture at a scroll position and a time. */
export function notes(at: number, t: number, stage: Stage): Paint[] {
  const { under, over, mixed, wiped } = cutAt(at, stage.tall), { width, height, scale } = stage, painted: Paint[] = [];
  if (over && wiped) {
    // The playhead carries the next shot in from the left.
    const edge = width * mixed;
    painted.push(ribbon([[edge, 0], [edge, height]], 3 * scale, { color: css(accent) }));
  }
  const frame = frameAt(under, at), picture = (): Take => ({ shot: under, frame, spots: spots(under, frame, stage) });
  if (under === "edit" && !over) painted.push(...boardNotes(stage, at, picture()));
  if (at > 7.9 && at < acts.road) painted.push(...caption(stage, at));
  if (at > 9.25 && at < acts.rain) painted.push(...holding(stage, at), ...strings(stage, at, t));
  if (at >= acts.rain && at < 12.1) painted.push(...voice(stage, at, t));
  // Lightning covers the cut into the storm.
  const flash = ramp(at, acts.rain - 0.06, acts.rain) - ramp(at, acts.rain, acts.rain + 0.22);
  if (flash > 0) painted.push(polygon(corners(whole(stage)), { color: "#dfe9f5", opacity: 0.85 * flash }));
  if (under === "sound" && !over) painted.push(...soundNotes(stage, at));
  if (under === "set" && !over) painted.push(...partNames(stage, at, picture()));
  if (at > 17 && at < acts.live) painted.push(...measured(stage, at));
  if (under === "live" && !over) painted.push(...liveNotes(stage, at, t, picture()));
  return painted;
}
