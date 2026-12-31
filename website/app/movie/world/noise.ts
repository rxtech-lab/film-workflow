import { BufferAttribute, BufferGeometry, DataTexture, DataUtils, HalfFloatType, LinearFilter, LinearMipmapLinearFilter, RedFormat, RepeatWrapping, RGBAFormat } from "three";

/** A small seeded generator, so every visitor gets the same world. */
export function seeded(seed: number) {
  let state = seed >>> 0;
  return () => {
    state = state + 0x6d2b79f5 | 0;
    let t = Math.imul(state ^ state >>> 15, 1 | state);
    t = t + Math.imul(t ^ t >>> 7, 61 | t) ^ t;
    return ((t ^ t >>> 14) >>> 0) / 4294967296;
  };
}

const tables = new Map<number, Float32Array>();
function table(seed: number) {
  let values = tables.get(seed);
  if (!values) {
    const next = seeded(seed * 7919 + 13);
    values = Float32Array.from({ length: 65536 }, next);
    tables.set(seed, values);
  }
  return values;
}
function value(x: number, y: number, seed: number) {
  const t = table(seed), xi = Math.floor(x), yi = Math.floor(y), a = x - xi, b = y - yi;
  const u = a * a * a * (a * (a * 6 - 15) + 10), v = b * b * b * (b * (b * 6 - 15) + 10);
  const x0 = (xi & 255) << 8, x1 = (xi + 1 & 255) << 8, y0 = yi & 255, y1 = yi + 1 & 255;
  return (t[x0 | y0] * (1 - u) + t[x1 | y0] * u) * (1 - v) + (t[x0 | y1] * (1 - u) + t[x1 | y1] * u) * v;
}
/** Layered value noise between 0 and 1, matching the terrain it was tuned for. */
export function fbm(x: number, y: number, seed: number, octaves = 6, ridged = false) {
  let total = 0, size = 0, amp = 1, k = 1;
  for (let o = 0; o < octaves; o++) {
    const n = value(x * k + 17 * o, y * k + 31 * o, seed + o);
    total += amp * (ridged ? 1 - Math.abs(2 * n - 1) : n);
    size += amp;
    amp *= 0.5;
    k *= 2;
  }
  return total / size;
}
export const smooth = (t: number) => { const x = t < 0 ? 0 : t > 1 ? 1 : t; return x * x * (3 - 2 * x); };
export const span = (from: number, to: number, count: number) => Array.from({ length: count }, (_, i) => from + (to - from) * i / (count - 1));

let since = 0;
/** Hands the page a turn every few milliseconds, so building a world never holds up scrolling. */
export function breathe(): Promise<void> | void {
  if (performance.now() - since < 7) return;
  return new Promise(resume => setTimeout(() => { since = performance.now(); resume(); }));
}

/** A surface over a grid of x and y positions. `shear` slides each row sideways, to follow a road. */
export async function terrain(xs: readonly number[], ys: readonly number[], height: (x: number, y: number) => number, keep: (z: number, x: number, y: number) => boolean = () => true, shear: (y: number) => number = () => 0) {
  const w = xs.length, h = ys.length, at = new Float32Array(w * h * 3), kept = new Uint8Array(w * h), index: number[] = [];
  for (let j = 0; j < h; j++) for (let i = 0; i < w; i++) {
    if (i === 0) await breathe();
    const k = j * w + i, x = xs[i] + shear(ys[j]), z = height(x, ys[j]);
    at.set([x, ys[j], z], k * 3);
    kept[k] = keep(z, x, ys[j]) ? 1 : 0;
  }
  for (let j = 0; j < h - 1; j++) for (let i = 0; i < w - 1; i++) {
    const a = j * w + i, b = a + 1, c = a + w, d = c + 1;
    if (kept[a] | kept[b] | kept[c] | kept[d]) index.push(a, b, d, a, d, c);
  }
  const geometry = new BufferGeometry();
  geometry.setAttribute("position", new BufferAttribute(at, 3));
  geometry.setIndex(index);
  geometry.computeVertexNormals();
  return geometry;
}

/** The same heights as a texture, for water that has to know where the ground is. */
export async function heightTexture([x0, y0, x1, y1]: readonly number[], size: number, height: (x: number, y: number) => number) {
  const data = new Uint16Array(size * size);
  for (let j = 0; j < size; j++, await breathe()) for (let i = 0; i < size; i++) data[j * size + i] = DataUtils.toHalfFloat(height(x0 + (x1 - x0) * (i + 0.5) / size, y0 + (y1 - y0) * (j + 0.5) / size));
  const texture = new DataTexture(data, size, size, RedFormat, HalfFloatType);
  texture.minFilter = texture.magFilter = LinearFilter;
  texture.needsUpdate = true;
  return texture;
}

/** Four channels of random values that tile. Shaders build all their noise from it. */
export function noiseTexture() {
  const size = 256, next = seeded(4177), data = Uint8Array.from({ length: size * size * 4 }, () => next() * 255.99);
  const texture = new DataTexture(data, size, size, RGBAFormat);
  texture.wrapS = texture.wrapT = RepeatWrapping;
  texture.magFilter = LinearFilter;
  texture.minFilter = LinearMipmapLinearFilter;
  texture.generateMipmaps = true;
  texture.needsUpdate = true;
  return texture;
}
