import { BackSide, Color, type IUniform, Mesh, ShaderMaterial, SphereGeometry, Vector3 } from "three";
import { noiseTexture } from "./noise";

type Rgb = readonly [number, number, number];
export const rgb = ([r, g, b]: Rgb) => new Color(r, g, b);
export type Uniforms = Record<string, IUniform>;

/** Noise for every shader. `lay` samples flat noise, `solid` wraps it around a shape. */
export const noise = /* glsl */`
uniform sampler2D uNoise;
float lay(vec2 p) { vec2 i = floor(p), f = fract(p); f = f * f * (3.0 - 2.0 * f); return textureLod(uNoise, (i + f + 0.5) / 256.0, 0.0).r; }
float fbm(vec2 p, int octaves) {
  float sum = 0.0, amp = 0.5, size = 0.0;
  for (int i = 0; i < 9; i++) { if (i >= octaves) break; sum += amp * lay(p); size += amp; amp *= 0.55; p = mat2(1.6, 1.2, -1.2, 1.6) * p + 17.3; }
  return sum / size;
}
float solid(vec3 p, vec3 n, int octaves) {
  vec3 w = pow(abs(n), vec3(4.0)); w /= w.x + w.y + w.z;
  float sum = 0.0;
  if (w.x > 0.05) sum += w.x * fbm(p.yz, octaves);
  if (w.y > 0.05) sum += w.y * fbm(p.xz + 31.7, octaves);
  if (w.z > 0.05) sum += w.z * fbm(p.xy + 73.1, octaves);
  return sum / (step(0.05, w.x) * w.x + step(0.05, w.y) * w.y + step(0.05, w.z) * w.z);
}
`;
let shared: IUniform | undefined;
export const noiseUniform = () => shared ??= { value: noiseTexture() };

export interface SkyLook {
  /** Height above the horizon and headings are in degrees, east of north. */
  sun: readonly [height: number, heading: number];
  /** Horizon, just above it, partway up, high, and overhead. */
  bands: readonly [Rgb, Rgb, Rgb, Rgb, Rgb];
  halo: Rgb;
  core: Rgb;
  cloud: Rgb;
  warm: Rgb;
  rim: Rgb;
  cover: readonly [number, number];
  seed: readonly [number, number];
  stars?: number;
  /** How quickly distance fades into the sky, per metre. */
  haze: number;
}

/** A graded sky with lit, broken cloud. Water and distance use it too, so everything agrees. */
export const skyCode = noise + /* glsl */`
uniform vec3 uSun, uBand0, uBand1, uBand2, uBand3, uBand4, uHalo, uCore, uCloud, uWarm, uRim;
uniform vec4 uCover; uniform float uStars, uHaze, uTime;
vec3 clearSky(vec3 d) {
  float h = max(d.z, 0.0), ahead = max(dot(d, uSun), 0.0);
  vec3 c = mix(uBand0, uBand1, smoothstep(0.0, 0.06, h)); c = mix(c, uBand2, smoothstep(0.05, 0.2, h)); c = mix(c, uBand3, smoothstep(0.16, 0.46, h)); c = mix(c, uBand4, smoothstep(0.42, 1.0, h));
  return c + uHalo * pow(ahead, 5.0);
}
vec3 skyAt(vec3 d, int detail) {
  float h = max(d.z, 0.0), ahead = max(dot(d, uSun), 0.0);
  vec3 c = clearSky(d) + uCore * pow(ahead, 900.0);
  if (uStars > 0.0) {
    vec2 g = vec2(atan(d.x, d.y) * 90.0, d.z * 150.0), id = floor(g); vec4 r = textureLod(uNoise, (id + 0.5) / 256.0, 0.0);
    c += uStars * smoothstep(0.09, 0.0, length(fract(g) - 0.2 - 0.6 * r.xy)) * step(0.86, r.z) * r.w * sqrt(h) * vec3(0.85, 0.92, 1.0);
  }
  vec2 p = d.xy / (h + 0.09) * vec2(0.55, 1.0) * 1.05 + uCover.zw + vec2(uTime * 0.012, 0.0);
  float puffs = fbm(p + 0.5 * lay(p * 1.7), detail), behind = fbm(p + vec2(0.10, 0.26) + 0.5 * lay(p * 1.7), max(3, detail - 3));
  float thick = smoothstep(uCover.x, uCover.y, puffs), edge = clamp((puffs - behind) * 6.0, 0.0, 1.0), warm = pow(0.5 * dot(d, uSun) + 0.5, 2.2);
  vec3 lit = mix(uCloud, uWarm, warm) + uRim * edge * warm * warm;
  return mix(c, lit, thick * mix(0.25, 0.94, smoothstep(0.012, 0.10, h)));
}
vec3 hazed(vec3 color, vec3 ray, float far) { return mix(clearSky(normalize(vec3(ray.xy, max(ray.z, 0.0) + 0.02 * length(ray)))), color, exp(-uHaze * far)); }
`;

export const heading = (height: number, east: number) => {
  const a = height * Math.PI / 180, b = east * Math.PI / 180;
  return new Vector3(Math.sin(b) * Math.cos(a), Math.cos(b) * Math.cos(a), Math.sin(a));
};

export function skyUniforms(look: SkyLook): Uniforms {
  const [b0, b1, b2, b3, b4] = look.bands.map(rgb), of = (value: unknown) => ({ value });
  return {
    uNoise: noiseUniform(), uTime: of(0), uSun: of(heading(...look.sun)), uBand0: of(b0), uBand1: of(b1), uBand2: of(b2), uBand3: of(b3), uBand4: of(b4),
    uHalo: of(rgb(look.halo)), uCore: of(rgb(look.core)), uCloud: of(rgb(look.cloud)), uWarm: of(rgb(look.warm)), uRim: of(rgb(look.rim)),
    uCover: of([...look.cover, ...look.seed]), uStars: of(look.stars ?? 0), uHaze: of(look.haze),
  };
}

export function dome(uniforms: Uniforms) {
  const mesh = new Mesh(new SphereGeometry(4000, 48, 32), new ShaderMaterial({
    uniforms, side: BackSide, depthWrite: false,
    vertexShader: "varying vec3 vRay; void main() { vRay = position; vec4 p = projectionMatrix * mat4(mat3(modelViewMatrix)) * vec4(position, 1.0); gl_Position = p.xyww; }",
    fragmentShader: skyCode + "varying vec3 vRay; void main() { gl_FragColor = vec4(skyAt(normalize(vRay), 8), 1.0); }",
  }));
  mesh.frustumCulled = false;
  mesh.renderOrder = 100;
  return mesh;
}
