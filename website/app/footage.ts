import { height, still, turn, width, type Paint, type Rect } from "./paint";

type Color = [red: number, green: number, blue: number];

const rgba = ([r, g, b]: Color, alpha: number) => `rgba(${r},${g},${b},${Math.max(0, alpha).toFixed(3)})`;

/** A stable pseudo-random number in [0, 1), so every visitor sees the same film. */
function scatter(index: number, salt: number) {
  const value = Math.sin(index * 127.1 + salt * 311.7) * 43758.5453;
  return value - Math.floor(value);
}

/**
 * A slow push in and back out around a point of interest. Points are fractions
 * of the still, so lights stay attached to the picture as the camera moves.
 */
function camera(shot: string, phase: number, push: number, focus: [number, number]) {
  const zoom = 1 + push * (1 - Math.cos(turn * phase)) / 2;
  const x = -width * (zoom - 1) * focus[0];
  const y = -height * (zoom - 1) * focus[1];
  return {
    picture: still(shot, { x, y, width: width * zoom, height: height * zoom }, { radius: 0 }),
    at: (px: number, py: number) => [x + px * width * zoom, y + py * height * zoom] as const,
  };
}

function glow([x, y]: readonly [number, number], radius: number, color: Color, alpha: number): Paint {
  return {
    kind: "shape", x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius,
    gradient: { type: "radial", colors: [[0, rgba(color, 1)], [0.35, rgba(color, 0.4)], [1, rgba(color, 0)]] },
    opacity: alpha,
  };
}

/** Evenly spaced banks. Each drifts to its neighbour's place over one loop. */
function mist(phase: number, y: number, size: number, color: Color, alpha: number): Paint[] {
  const banks = 6;
  return Array.from({ length: banks }, (_, i) => {
    const across = (i + phase) / banks;
    const x = across * (width + 2 * size) - size;
    return glow([x, y + 24 * Math.sin(turn * across * 2)], size, color, alpha);
  });
}

/** Backlit sea spray, blown the same way as her hair. */
function spray(phase: number): Paint[] {
  return Array.from({ length: 34 }, (_, i) => {
    const size = 1.5 + 3 * scatter(i, 1) ** 2;
    const across = (scatter(i, 2) + 1 - phase) % 1;
    return {
      kind: "shape", width: size, height: size, radius: size / 2,
      x: across * (width + 20) - 10,
      y: height * (0.3 + 0.66 * scatter(i, 3)) + 22 * Math.sin(turn * (across * 2 + scatter(i, 4))),
      color: "#ffc48a",
      opacity: (0.18 + 0.5 * scatter(i, 5)) * Math.sin(Math.PI * across),
    };
  });
}

function rain(phase: number, count: number, alpha: number): Paint[] {
  return Array.from({ length: count }, (_, i) => {
    const near = scatter(i, 6);
    const length = 34 + 70 * near;
    const travel = height + length;
    // Whole passes per loop bring every streak back to where it began.
    const passes = 5 + Math.round(3 * near);
    const y = ((scatter(i, 7) + phase * passes) % 1) * travel - length;
    const slant = 0.16;
    return {
      kind: "shape", y, x: scatter(i, 8) * (width + 160) - slant * y,
      points: [[0, 0], [0.8 + near, 0], [0.8 + near - slant * length, length], [-slant * length, length]],
      color: "#d9e6ee", opacity: alpha * (0.35 + 0.65 * near),
    };
  });
}

export const film = {
  coast(phase: number): Paint[] {
    const { picture, at } = camera("coast", phase, 0.05, [0.72, 0.42]);
    return [
      picture,
      glow(at(0.6, 0.5), 420, [255, 150, 60], 0.11 + 0.05 * Math.sin(turn * phase)),
      ...mist(phase, height * 0.8, 260, [255, 170, 110], 0.07),
      ...spray(phase),
    ];
  },
  shore(phase: number): Paint[] {
    const { picture } = camera("shore", phase, 0.045, [0.88, 0.66]);
    return [
      picture,
      ...mist(phase, height * 0.6, 330, [188, 206, 214], 0.2),
      { kind: "shape", x: 384, y: 587, width: 512, height: 70, radius: 10, color: "#0a0d0f", opacity: 0.72 },
      {
        kind: "text", text: "Black sand beneath my feet.", x: width / 2, y: 600, align: "center",
        font: "700 36px Helvetica, Arial, sans-serif", fontSize: 36, color: "#ffffff",
      },
    ];
  },
  road(phase: number): Paint[] {
    const { picture, at } = camera("road", phase, 0.06, [0.75, 0.62]);
    const brake = 0.5 + 0.12 * Math.sin(turn * phase * 2);
    return [
      picture,
      ...mist(phase, height * 0.33, 300, [176, 184, 196], 0.17),
      glow(at(0.731, 0.64), 34, [255, 56, 24], brake),
      glow(at(0.779, 0.636), 26, [255, 56, 24], brake),
    ];
  },
  rain(phase: number): Paint[] {
    const { picture, at } = camera("rain", phase, 0.045, [0.64, 0.4]);
    // Headlights shimmer through the wet glass.
    const shimmer = 0.42 + 0.1 * Math.sin(turn * phase * 3) + 0.06 * Math.sin(turn * phase * 7);
    return [
      picture,
      glow(at(0.6375, 0.402), 130, [255, 190, 110], shimmer),
      glow(at(0.667, 0.402), 130, [255, 190, 110], shimmer),
      glow(at(0.65, 0.52), 210, [255, 140, 50], shimmer * 0.4),
      ...rain(phase, 52, 0.3),
    ];
  },
  lighthouse(phase: number): Paint[] {
    const { picture, at } = camera("lighthouse", phase, 0.04, [0.8, 0.24]);
    const [x, y] = at(0.794, 0.2315);
    const reach = 900;
    const swing = Math.PI + 0.05 * Math.sin(turn * phase);
    const flare = ((1 + Math.sin(turn * phase)) / 2) ** 3;
    const edge = (angle: number): [number, number] =>
      [reach + reach * Math.cos(angle), reach + reach * Math.sin(angle)];
    return [
      picture,
      // Nested cones feather the edge of the beam. The box centres each gradient
      // on the lamp, and the points cut the cone out of it.
      ...[0.03, 0.05, 0.07, 0.09, 0.11].map((spread): Paint => ({
        kind: "shape", x: x - reach, y: y - reach, width: 2 * reach, height: 2 * reach,
        points: [[reach, reach], edge(swing - spread), edge(swing + spread)],
        gradient: {
          type: "radial",
          colors: [[0, rgba([255, 196, 120], 1)], [0.5, rgba([255, 170, 90], 0.15)], [1, rgba([255, 170, 90], 0)]],
        },
        opacity: 0.09 + 0.06 * flare,
      })),
      glow([x, y], 80 + 70 * flare, [255, 200, 120], 0.34 + 0.28 * flare),
      ...mist(phase, height * 0.86, 280, [120, 150, 170], 0.13),
      ...rain(phase, 34, 0.17),
    ];
  },
};

/** Names a shot's light and weather, so magic move carries them along with the picture. */
const named = (shot: string, layers: Paint[]) => layers.map((layer, i) => ({ ...layer, magicId: `${shot}-air-${i}` }));

/** A filmed shot, full frame. */
export function filmed(shot: "coast" | "lighthouse", phase: number): Paint[] {
  const [picture, ...air] = film[shot](phase);
  return [picture, ...named(shot, air)];
}

/** The same shot inside a diagram. Its light and weather fade as it shrinks, and return as it grows. */
export function framed(shot: "coast" | "lighthouse", frame: Rect, style?: Partial<Paint>): Paint[] {
  const scale = Math.max(frame.width / width, frame.height / height);
  const x = frame.x + (frame.width - width * scale) / 2, y = frame.y + (frame.height - height * scale) / 2;
  const air = film[shot](0).slice(1).map((layer): Paint => ({
    ...layer, opacity: 0, x: x + layer.x * scale, y: y + layer.y * scale,
    ...layer.width !== undefined && { width: layer.width * scale },
    ...layer.height !== undefined && { height: layer.height * scale },
    ...layer.radius !== undefined && { radius: layer.radius * scale },
    ...layer.points && { points: layer.points.map(([px, py]): [number, number] => [px * scale, py * scale]) },
  }));
  return [still(shot, frame, style), ...named(shot, air)];
}
