import { BufferAttribute, BufferGeometry, type Camera, DirectionalLight, type Group, InstancedMesh, Matrix4, Mesh, PointLight, Quaternion, Scene, ShaderMaterial, type Texture, Vector3 } from "three";
import type { Place } from "./engine";
import { ramp } from "../stage";
import { detailed, lit, matte } from "./materials";
import { boulder, box, glare, lathe, lighthouse, put, setPower, shaft } from "./models";
import { fbm, heightTexture, seeded, smooth, span, terrain } from "./noise";
import { dome, heading, rgb, skyCode, skyUniforms, type SkyLook, type Uniforms } from "./sky";

export const evening: SkyLook = {
  sun: [4.5, -112], bands: [[0.30, 0.20, 0.17], [0.21, 0.185, 0.20], [0.085, 0.125, 0.175], [0.030, 0.062, 0.115], [0.012, 0.028, 0.060]],
  halo: [0.62, 0.25, 0.09], core: [18, 8, 2.4], cloud: [0.030, 0.040, 0.060], warm: [0.20, 0.095, 0.075], rim: [1.5, 0.48, 0.14], cover: [0.44, 0.64], seed: [3.1, 0.7], haze: 0.0011,
};
export const night: SkyLook = {
  sun: [24, -128], bands: [[0.030, 0.052, 0.085], [0.018, 0.036, 0.066], [0.007, 0.016, 0.036], [0.004, 0.010, 0.024], [0.002, 0.006, 0.016]],
  halo: [0.020, 0.032, 0.050], core: [0, 0, 0], cloud: [0.010, 0.016, 0.027], warm: [0.030, 0.042, 0.062], rim: [0.05, 0.07, 0.10], cover: [0.50, 0.72], seed: [7.4, 2.2], stars: 1.4, haze: 0.0010,
};

const LIGHT = [34, 96] as const;
/** How far the lamp turns, in radians, to face the camera. Under half a turn, so only one beam ever passes it. */
const TURN = 2.7;
function ground(x: number, y: number) {
  const warp = 26 * (fbm(x / 60, y / 60, 11) - 0.5) + 9 * (fbm(x / 13, y / 13, 21, 4) - 0.5);
  const d1 = Math.min(x + 150, 74 - x, 34 - Math.abs(y - 100 - 0.1 * x)) + warp, d2 = Math.min(-(x + 16) * 0.9 - 0.25 * (y - 10), 70 - Math.abs(y - 6)) + warp * 0.8, d = Math.max(d1, d2);
  if (d < -16) return -7;
  const cliff = 17 + 6 * fbm(x / 40, y / 40, 31, 3) - (d2 > d1 ? 8.5 : 0), step = fbm(x / 9, y / 9, 41, 5, true);
  const block = Math.floor(fbm(x / 7, y / 7, 101, 3) * 9) / 9 + 0.35 * Math.floor(fbm(x / 2.6, y / 2.6, 111, 3) * 8) / 8, chips = fbm(x / 1.7, y / 1.7, 121, 4, true);
  const face = smooth((d + 3 * step + 5.5 * (block - 0.65) + 1.5 * (chips - 0.5)) / 9);
  const terraces = face + 0.042 * Math.sin(face * 24 + 4 * step + 7 * fbm(x / 23, y / 23, 81, 3)) * smooth(2.2 * fbm(x / 11, y / 11, 91, 3) - 0.3);
  const top = 3.2 * (fbm(x / 28, y / 28, 51, 5) - 0.4) + Math.min(60, Math.max(0, d - 10)) * 0.06;
  const z = -7 + (cliff + 7) * terraces + top * face + 3.3 * (step - 0.5) * (1 - Math.abs(2 * face - 1)), near = smooth((Math.hypot(x - LIGHT[0], y - LIGHT[1]) - 7) / 9);
  return z * near + 23.2 * (1 - near);
}

/** Cliffs: layered stone, turf where it is flat, black and wet by the water. */
const cliff = /* glsl */`
  vec3 Q = P * vec3(0.35, 0.35, 1.5) * 1.2; float big = solid(Q, W, 6), fine = solid(P * 2.4, W, 5), patchy = fbm(P.xy * 0.2, 5);
  vec3 stone = mix(vec3(0.030, 0.027, 0.027), vec3(0.105, 0.092, 0.084), smoothstep(0.30, 0.54, big)); stone = mix(stone, vec3(0.26, 0.225, 0.19), smoothstep(0.54, 0.76, big));
  vec3 turf = mix(vec3(0.045, 0.060, 0.018), vec3(0.15, 0.13, 0.045), smoothstep(0.35, 0.65, patchy)) * (0.6 + 0.8 * fine);
  float grass = smoothstep(0.70, 0.88, W.z + (fine - 0.5) * 0.5) * smoothstep(5.0, 10.0, P.z), wet = 1.0 - smoothstep(1.0, 5.0, P.z + big * 5.0 - 2.0);
  diffuseColor.rgb = mix(mix(stone, turf, grass), vec3(0.011), wet) * (0.55 + 0.9 * smoothstep(0.25, 0.65, fine));
  roughnessFactor = 0.88 - 0.6 * wet;
  float detail = exp(-far * 0.004); normal = raise(normal, V, big * 1.5 + fine * 0.28 * detail, 1.0);
`;

/** Eight swells. Returns the shift of a point, and adds up its slope. */
const swell = /* glsl */`
vec3 swell(vec2 p, float t, float size, float far, out vec2 slope, out float crest) {
  vec3 moved = vec3(0.0); slope = vec2(0.0); crest = 0.0; float span = 38.0, high = 0.62 * size, turn = 0.0;
  for (int i = 0; i < 9; i++) {
    float a = uWind + 0.95 * sin(turn * 2.4 + 0.6), k = 6.2832 / span, w = sqrt(9.8 * k); vec2 d = vec2(sin(a), cos(a));
    float keep = 1.0 - smoothstep(span * 5.0, span * 26.0, far), f = dot(d, p) * k - w * t + turn * 5.1, s = sin(f), c = cos(f), h = high * keep;
    moved += vec3(-d * s * h * 0.85, c * h); slope += -d * k * h * s; crest += c * h * k; span *= 0.66; high *= 0.72; turn += 1.0;
  }
  return moved;
}
`;

const landAt = /* glsl */`uniform sampler2D uHeights; uniform vec4 uBounds;
float landAt(vec2 p) { vec2 q = (p - uBounds.xy) / (uBounds.zw - uBounds.xy); return any(lessThan(q, vec2(0.0))) || any(greaterThan(q, vec2(1.0))) ? -7.0 : textureLod(uHeights, q, 0.0).r; }
`;

/** The open sea, always centred on the camera. It reflects the sky and the land's outline, and breaks white against the rocks. */
export function sea(sky: Uniforms, options: { heights: Texture; bounds: readonly number[]; size: number; wind: number; deep: readonly [number, number, number]; light: readonly [number, number, number]; land: readonly [number, number, number]; level?: number }) {
  const rings = 230, sides = 300, at = new Float32Array((rings + 1) * (sides + 1) * 3), index: number[] = [];
  for (let i = 0; i <= rings; i++) for (let k = 0; k <= sides; k++) {
    const r = 3500 * (i / rings) ** 3.6 + i * 0.12, a = k / sides * 2 * Math.PI;
    at.set([r * Math.cos(a), r * Math.sin(a), 0], (i * (sides + 1) + k) * 3);
    if (i < rings && k < sides) { const p = i * (sides + 1) + k, q = p + sides + 1; index.push(p, q, q + 1, p, q + 1, p + 1); }
  }
  const geometry = new BufferGeometry();
  geometry.setAttribute("position", new BufferAttribute(at, 3));
  geometry.setIndex(index);
  const material = new ShaderMaterial({
    uniforms: { ...sky, uHeights: { value: options.heights }, uBounds: { value: options.bounds }, uSize: { value: options.size }, uWind: { value: options.wind }, uDeep: { value: rgb(options.deep) }, uLight: { value: rgb(options.light) }, uLand: { value: rgb(options.land) }, uLevel: { value: options.level ?? 0 }, uLamp: { value: new Vector3() }, uGlow: { value: 0 } },
    vertexShader: /* glsl */`uniform float uTime, uSize, uWind, uLevel; varying vec3 vP; varying vec2 vFlat; varying float vDeep; ${landAt} ${swell}
      void main() { vec2 s, flatAt = position.xy + cameraPosition.xy; float c, far = length(position.xy); vFlat = flatAt; vDeep = smoothstep(-0.1, 2.6, uLevel - landAt(flatAt)); vP = vec3(flatAt, 0.0) + swell(flatAt, uTime, uSize * vDeep, far, s, c); vP.z += uLevel; gl_Position = projectionMatrix * viewMatrix * vec4(vP, 1.0); }`,
    fragmentShader: /* glsl */`${skyCode} uniform float uSize, uWind, uGlow; uniform vec3 uDeep, uLight, uLand, uLamp; varying vec3 vP; varying vec2 vFlat; varying float vDeep; ${landAt} ${swell}
      float ripple(vec2 p) { return fbm(p * 0.9 + uTime * vec2(0.16, 0.22), 4) + 0.55 * fbm(p * 3.1 - uTime * vec2(0.3, 0.12), 3); }
      void main() {
        vec3 ray = vP - cameraPosition; float far = length(ray); ray /= far; vec2 slope; float crest; swell(vFlat, uTime, uSize * vDeep, far, slope, crest);
        float near = exp(-far * 0.010), e = 0.05 + far * 0.0012, h = ripple(vFlat); slope += vec2(ripple(vFlat + vec2(e, 0.0)) - h, ripple(vFlat + vec2(0.0, e)) - h) / e * (0.03 + 0.13 * near);
        vec3 N = normalize(vec3(-slope, 1.0)); float facing = max(dot(-ray, N), 0.02), F = 0.02 + 0.98 * pow(1.0 - facing, 5.0); vec3 R = reflect(ray, N); R.z = abs(R.z) + 0.015;
        R = normalize(mix(R, vec3(R.xy, R.z + 0.12), 1.0 - near)); vec3 mirror = skyAt(R, 4); float hit = 0.0, reach = 3.0;
        for (int i = 0; i < 14; i++) { vec3 q = vP + R * reach; hit = max(hit, smoothstep(-1.0, 2.5, landAt(q.xy) - q.z)); reach *= 1.32; }
        mirror = mix(mirror, uLand, hit * 0.92);
        vec3 H = normalize(uSun - ray); float glint = pow(max(dot(N, H), 0.0), 900.0) * 90.0 + pow(max(dot(N, H), 0.0), 140.0) * 6.0;
        vec3 through = uDeep * (1.0 + 2.4 * smoothstep(0.0, 0.5, crest)) + uDeep * uLight * 0.35;
        vec3 color = mix(through, mirror, F) + uLight * glint * F * 2.2 * (1.0 - hit);
        // Lamplight on the water, below the tower.
        vec3 L = normalize(uLamp - vP), G = normalize(L - ray); color += uGlow * vec3(1.0, 0.62, 0.27) * pow(max(dot(N, G), 0.0), 220.0) * 0.9;
        float land = landAt(vP.xy); for (int i = 0; i < 6; i++) { float a = float(i) * 1.047; vec2 o = vec2(cos(a), sin(a)); land = max(land, max(landAt(vP.xy + o * 1.6) - 0.8, landAt(vP.xy + o * 3.6) - 2.6)); }
        float depth = vP.z - land, lace = fbm(vFlat * 0.85 + vec2(0.0, uTime * 0.12), 7), fine = fbm(vFlat * 3.3 - uTime * 0.05, 5);
        float shore = exp(-max(depth - 0.6 - 0.5 * sin(uTime * 0.8 + lace * 9.0), 0.0) / 1.9) * step(-40.0, depth);
        float white = smoothstep(0.46, 0.74, shore * 0.62 + (lace - 0.5) * 1.5 + (fine - 0.5) * 0.7) + smoothstep(0.24, 0.62, crest * 0.8 + (lace - 0.5) * 1.1) * smoothstep(0.42, 0.62, fine) * 0.55;
        color = mix(color, (uLight * 0.12 + clearSky(vec3(0.0, 0.0, 1.0)) * 1.6 + uBand1 * 0.5) * (0.55 + 0.5 * fine), clamp(white, 0.0, 0.92));
        gl_FragColor = vec4(hazed(color, ray * far, far), 1.0);
      }`,
  });
  const mesh = new Mesh(geometry, material);
  mesh.frustumCulled = false;
  return mesh;
}

let built: Promise<Awaited<ReturnType<typeof build>>> | undefined;
const bounds = [-180, -60, 130, 160] as const;
/** The headland is slow to make, and day and night share it. */
const headland = () => built ??= build();
async function build() {
  const next = seeded(7), kinds = Array.from({ length: 6 }, (_, k) => ({ geometry: boulder(k, 3), at: [] as Matrix4[] })), turned = new Quaternion();
  for (let tries = 0, count = 0; tries < 9000 && count < 700; tries++) {
    const x = -70 + 165 * next(), y = 30 + 68 * next(), z = ground(x, y);
    if (z < -3.4 || z > 1.6) continue;
    const size = 0.35 + 2.3 * next() ** 3.2;
    turned.set(next() - 0.5, next() - 0.5, next() - 0.5, next() - 0.5).normalize();
    kinds[count++ % 6].at.push(new Matrix4().compose(new Vector3(x, y, z + 0.12 * size), turned, new Vector3(size, size, size)));
  }
  return { land: await terrain([...span(-170, -60, 110), ...span(-59.6, 100, 420), ...span(101, 120, 20)], [...span(-28, 40, 70), ...span(40.4, 100, 200), ...span(101, 150, 30)], ground, z => z > -6.5), heights: await heightTexture(bounds, 384, ground), stones: kinds };
}

export async function coast(dark: boolean): Promise<Place> {
  const look = dark ? night : evening, sky = skyUniforms(look), scene = new Scene(), { land, heights, stones } = await headland(), rock = detailed(matte([0.1, 0.1, 0.1], 0.9), cliff, {}, sky);
  const ground_ = new Mesh(land, rock);
  ground_.castShadow = ground_.receiveShadow = true;
  scene.add(dome(sky), ground_);
  for (const { geometry, at } of stones) {
    const many = new InstancedMesh(geometry, rock, at.length);
    at.forEach((matrix, i) => many.setMatrixAt(i, matrix));
    scene.add(many);
  }
  const dirt = "float worn = fbm(P.xy * 3.0 + P.z * 0.7, 6), streak = fbm(vec2(atan(P.y - 96.0, P.x - 34.0) * 6.0, P.z * 0.25), 5); diffuseColor.rgb *= 0.55 + 0.6 * smoothstep(0.25, 0.7, worn) * (0.55 + 0.7 * streak); roughnessFactor += 0.2 * (worn - 0.5);";
  const white = detailed(matte([0.72, 0.70, 0.65], 0.6), dirt, {}, sky), red = detailed(matte([0.34, 0.030, 0.018], 0.5), dirt, {}, sky), iron = matte([0.03, 0.03, 0.033], 0.5, 0.4), slate = detailed(matte([0.05, 0.05, 0.056], 0.6), dirt, {}, sky);
  const window = lit([1, 0.52, 0.19], dark ? 2.2 : 3), tower = put(lighthouse(white, red, iron, lit([1, 0.63, 0.27], dark ? 16 : 14), window), [LIGHT[0], LIGHT[1], 23.1], scene), house = keeper(white, slate, window);
  put(house, [LIGHT[0] - 9.5, LIGHT[1] + 0.5, 23], scene).rotation.z = 0.12;
  for (const group of [tower, house]) group.traverse(part => { part.castShadow = part.receiveShadow = true; });

  const sun = new DirectionalLight(rgb(dark ? [0.50, 0.68, 1] : [1, 0.5, 0.23]), dark ? 1.1 : 8);
  sun.position.copy(heading(look.sun[0] + 3, look.sun[1])).multiplyScalar(260).add(new Vector3(0, 80, 10));
  sun.target.position.set(0, 80, 10);
  sun.castShadow = true;
  sun.shadow.mapSize.set(2048, 2048);
  Object.assign(sun.shadow.camera, { left: -150, right: 150, top: 80, bottom: -60, near: 10, far: 560 });
  sun.shadow.bias = -0.0006;
  sun.shadow.normalBias = 0.35;
  const lamp = new Vector3(LIGHT[0], LIGHT[1], 23.1 + 19.45), glow = new PointLight(rgb([1, 0.7, 0.4]), dark ? 900 : 500, 60);
  glow.position.copy(lamp).add(new Vector3(3, -6, 1));
  const water = sea(sky, {
    heights, bounds, size: 1, wind: dark ? 3.6 : 3.4, deep: dark ? [0.0022, 0.0055, 0.0090] : [0.0045, 0.014, 0.018],
    light: dark ? [0.10, 0.15, 0.24] : [2.6, 1.15, 0.45], land: dark ? [0.0035, 0.005, 0.008] : [0.040, 0.026, 0.018],
  });
  water.material.uniforms.uLamp.value.copy(lamp);
  water.material.uniforms.uGlow.value = dark ? 0.7 : 0.1;
  const beams = [shaft(0.5, 10, 190), shaft(0.5, 10, 190)], shine = glare(150), away = new Vector3(), toward = new Vector3(), up = new Vector3(0, 0, 1);
  shine.position.copy(lamp);
  scene.add(sun, sun.target, glow, water, shine, ...beams);
  const place: Place = {
    scene, sky, exposure: dark ? 1.85 : 1.3, bloom: dark ? 0.16 : 0.10, ambient: dark ? 1.3 : 1.15, still: true,
    update(t: number, camera: Camera) {
      sky.uTime.value = t;
      const { facing } = place;
      toward.copy(camera.position).sub(lamp);
      const level = Math.hypot(toward.x, toward.y), ahead = Math.atan2(toward.x, toward.y), drop = toward.z / level;
      const turned = facing === undefined ? -2.2 + t * 0.62 : ahead - TURN * (1 - facing);
      // The beams run level, and the near one dips to meet the camera as it comes round.
      const dip = facing === undefined ? 0 : drop * ramp(facing, 0.6, 1);
      shine.visible = facing !== undefined;
      if (facing !== undefined) {
        shine.quaternion.copy(camera.quaternion);
        setPower(shine, Math.max(0, Math.cos(turned - ahead)) ** 14);
      }
      beams.forEach((beam, k) => {
        const a = turned + k * Math.PI;
        away.set(Math.sin(a), Math.cos(a), k ? -dip : dip).normalize();
        beam.position.copy(lamp).addScaledVector(away, 1.4);
        beam.quaternion.setFromUnitVectors(up, away);
        // The lamp flares as a beam sweeps past the camera.
        const flare = Math.max(0, Math.cos(a - ahead)) ** 40;
        setPower(beam, (dark ? 0.9 : 0.5) * (1 + 2.5 * flare));
      });
    },
  };
  return place;
}

function keeper(white: Mesh["material"], slate: Mesh["material"], window: Mesh["material"]): Group {
  const house = lathe([[0, 0], [0, 0]], slate as never, 3) as unknown as Group, wall = white as never, roof = slate as never, pane = window as never;
  house.add(box([9, 5.2, 4.4], [0, 0, 1.2], wall), box([0.9, 0.9, 2], [3.3, 0, 6], wall));
  for (const s of [-1, 1]) {
    const side = box([9.7, 3.85, 0.18], [0, 1.45 * s, 4.5], roof);
    side.rotation.x = -0.70 * s;
    house.add(side);
  }
  for (const s of [-1, 1]) {
    const gable = new Mesh(new BufferGeometry(), wall);
    gable.geometry.setAttribute("position", new BufferAttribute(new Float32Array(s > 0 ? [4.5, -2.6, 3.4, 4.5, 2.6, 3.4, 4.5, 0, 5.5] : [-4.5, 2.6, 3.4, -4.5, -2.6, 3.4, -4.5, 0, 5.5]), 3));
    gable.geometry.computeVertexNormals();
    house.add(gable);
  }
  for (const x of [-3, 3]) house.add(box([1.24, 0.1, 1.5], [x, -2.62, 1.7], roof), box([0.5, 0.1, 1.3], [x - 0.28, -2.66, 1.7], pane), box([0.5, 0.1, 1.3], [x + 0.28, -2.66, 1.7], pane));
  house.add(box([1.1, 0.1, 2.3], [0.2, -2.62, 1.35], roof));
  return house;
}
