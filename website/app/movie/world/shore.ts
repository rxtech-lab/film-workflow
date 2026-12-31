import { BufferAttribute, DirectionalLight, InstancedMesh, Matrix4, Mesh, Quaternion, Scene, ShaderMaterial, Vector3 } from "three";
import { sea } from "./coast";
import { type Place, Mirror, mirrorCode } from "./engine";
import { detailed, matte } from "./materials";
import { boulder, contact, traveler } from "./models";
import { fbm, heightTexture, seeded, smooth, span, terrain } from "./noise";
import { dome, heading, rgb, skyCode, skyUniforms, type SkyLook } from "./sky";

const morning: SkyLook = {
  sun: [7, -24], bands: [[0.52, 0.48, 0.45], [0.34, 0.39, 0.44], [0.15, 0.22, 0.30], [0.09, 0.13, 0.18], [0.05, 0.075, 0.11]],
  halo: [0.70, 0.40, 0.20], core: [9, 5.6, 3], cloud: [0.085, 0.120, 0.160], warm: [0.27, 0.25, 0.25], rim: [1.2, 0.72, 0.42], cover: [0.40, 0.64], seed: [1.4, 5.1], haze: 0.0010,
};
/** Black sand, rising to the right. */
const beach = (x: number, y: number) => 0.055 * x + 0.10 * (fbm(x / 9, y / 14, 5, 4) - 0.5) + 0.022 * (fbm(x / 1.1, y / 1.9, 9, 4) - 0.5);
const towers = [[-47, 168, 11, 52, 0.55], [-28, 184, 7.5, 34, 0.75], [-66, 196, 13, 40, 0.5], [-17, 176, 4, 17, 0.9]] as const;
function stacks(x: number, y: number) {
  const warp = 9 * (fbm(x / 13, y / 13, 21, 5) - 0.5) + 5 * (Math.floor(fbm(x / 5, y / 5, 31, 3) * 9) / 9 - 0.5);
  let z = -6;
  for (const [cx, cy, r, h, lean] of towers) {
    const k = Math.min(1, Math.max(0, 1.25 - (Math.hypot(x - cx, (y - cy) * 0.8) + warp * r / 11) / r));
    if (k > 0) z = Math.max(z, -6 + (h + 6) * Math.min(1, 1.45 * k ** lean) * (0.88 + 0.24 * fbm(x / 6, y / 6, 41, 4)));
  }
  const d = x - 74 - 0.10 * (y - 60) + 2 * warp;
  return y > 40 && d > 0 ? Math.max(z, -6 + 66 * smooth(d / 26) * (0.75 + 0.5 * fbm(x / 30, y / 30, 51, 5))) : z;
}

/** The water that runs up the sand, and the breakers behind it. */
const wash = /* glsl */`
float swing() { return sin(uTime * 1.15 - 0.9); }
float level(vec2 p, float ground, out float white, out float inside) {
  float ragged = 2.4 * (fbm(vec2(p.y / 7.0, 61.0), 4) - 0.5) + 5.0 * (fbm(vec2(p.y / 24.0, 67.0), 3) - 0.5), crumple = fbm(p / vec2(2.2, 3.4), 4);
  inside = 3.4 + 2.1 * swing() + ragged - p.x; float within = max(inside, 0.0), z = max(ground + 0.03 * (1.0 - exp(-within * 2.2)), -0.10);
  white = exp(-within / 0.55) * 0.75 + 0.42 * exp(-within / 6.5);
  for (int k = 0; k < 4; k++) {
    float id = float(k), phase = fract(uTime * 0.105 + id / 4.0), line = -44.0 + 45.0 * phase + 6.0 * (fbm(vec2(p.y / 26.0 + id * 7.0, 81.0), 3) - 0.5), strong = smoothstep(0.0, 0.25, phase) * (1.0 - smoothstep(0.78, 1.0, phase));
    float d = p.x - line, crest = d > 0.0 ? exp(-d * d / 0.6) : exp(-d * d / 6.8), high = strong * (0.55 + 0.6 * fbm(vec2(p.y / 16.0 + id * 3.0, 87.0), 3));
    z += 0.95 * high * crest * (0.8 + 0.4 * crumple); white += strong * (d > 0.0 ? exp(-d * d) * 1.3 : exp(d / 6.5) * 0.62) * (0.55 + 0.9 * crumple) * smoothstep(0.18, 0.4, phase);
  }
  return z;
}
`;

export async function shore(): Promise<Place> {
  const sky = skyUniforms(morning), scene = new Scene(), basalt = detailed(matte([0.04, 0.04, 0.04], 0.72), `
    float column = solid(P * vec3(0.9, 0.9, 0.12) * 0.9, W, 7), chip = solid(P * 0.9, W, 5);
    diffuseColor.rgb = mix(mix(vec3(0.012, 0.012, 0.014), vec3(0.045, 0.043, 0.044), smoothstep(0.28, 0.5, column)), vec3(0.13, 0.122, 0.115), smoothstep(0.5, 0.74, column)) * (0.6 + 0.8 * chip);
    float wet = 1.0 - smoothstep(0.5, 4.0, P.z); diffuseColor.rgb *= 1.0 - 0.6 * wet; roughnessFactor = 0.8 - 0.45 * wet; normal = raise(normal, V, column * 1.6 + chip * 0.25, 1.0);`, {}, sky);
  const marks: Mesh[] = [], mirror: Mirror = new Mirror(0.36, () => [sand, sheet, water, ...marks]);
  const sand: Mesh = new Mesh(await terrain([...span(-14, 16, 200), ...span(16.4, 90, 60)], [...span(-4, 40, 220), ...span(40.6, 420, 110)], beach), detailed(matte([0.04, 0.04, 0.04], 0.92), `
    float fine = fbm(P.xy * 38.0, 4) * exp(-far * 0.09) + 0.5 * (1.0 - exp(-far * 0.09)), broad = fbm(P.xy * 0.45, 6), soaked = 1.0 - smoothstep(0.08, 0.52, P.z + (broad - 0.5) * 0.5);
    vec3 dry = mix(vec3(0.010, 0.010, 0.012), vec3(0.042, 0.041, 0.042), smoothstep(0.35, 0.66, fine)); diffuseColor.rgb = mix(dry, vec3(0.010, 0.011, 0.013), soaked); roughnessFactor = 0.95;
    normal = raise(normal, V, fine * 0.012 * (1.0 - 0.9 * soaked) + broad * 0.10, 1.0);
    float grazing = pow(1.0 - max(dot(normalize(cameraPosition - P), vec3(0.0, 0.0, 1.0)), 0.0), 5.0);
    totalEmissiveRadiance += mirrored(P, (vec2(fine, fbm(P.yx * 1.7, 4)) - 0.5) * 0.03, 0.012 + 0.02 * (1.0 - soaked)) * (0.03 + 0.97 * grazing) * (0.08 + 0.80 * soaked);`, mirror.uniforms, sky, mirrorCode));
  const cliffs = [new Mesh(await terrain(span(-90, 10, 210), span(140, 226, 180), stacks, z => z > -5.5), basalt), new Mesh(await terrain(span(52, 190, 150), span(42, 420, 220), stacks, z => z > -4), basalt)];
  scene.add(dome(sky), sand, ...cliffs);

  const next = seeded(11), turned = new Quaternion(), kinds = Array.from({ length: 5 }, (_, k) => ({ geometry: boulder(k + 20, 2), at: [] as Matrix4[] }));
  for (let i = 0; i < 170; i++) {
    const x = 4 + 30 * next(), y = 10 + 94 * next() ** 1.6, size = 0.05 + 0.55 * next() ** 5;
    turned.set(next() - 0.5, next() - 0.5, next() - 0.5, next() - 0.5).normalize();
    kinds[i % 5].at.push(new Matrix4().compose(new Vector3(x, y, beach(x, y) + size * 0.1), turned, new Vector3(size, size, size)));
  }
  for (const { geometry, at } of kinds) {
    const many = new InstancedMesh(geometry, basalt, at.length);
    at.forEach((matrix, i) => many.setMatrixAt(i, matrix));
    scene.add(many);
  }

  const heights = (x: number, y: number) => x > -40 && x < 90 && y < 140 ? Math.max(beach(x, y), stacks(x, y)) : stacks(x, y), bounds = [-120, -20, 100, 260] as const;
  const water = sea(sky, { heights: await heightTexture(bounds, 320, heights), bounds, size: 0.62, wind: 1.5, deep: [0.006, 0.020, 0.024], light: [1.7, 1.15, 0.72], land: [0.030, 0.032, 0.036], level: -0.12 });
  const film = await terrain([...span(-46, -8, 120), ...span(-7.8, 9, 150)], [...span(-3, 40, 200), ...span(40.5, 150, 150)], beach);
  film.deleteAttribute("normal");
  film.setAttribute("normal", new BufferAttribute(new Float32Array(film.attributes.position.count * 3), 3));
  const sheet: Mesh = new Mesh(film, new ShaderMaterial({
    uniforms: { ...sky, ...mirror.uniforms, uLight: { value: rgb([1.9, 1.3, 0.85]) } }, transparent: true,
    vertexShader: /* glsl */`${skyCode} ${wash} varying vec3 vP, vN; varying float vWhite, vInside;
      void main() { float w, i, e = 0.12 + abs(position.y) * 0.004; float z = level(position.xy, position.z, vWhite, vInside), zx = level(position.xy + vec2(e, 0.0), position.z + 0.055 * e, w, i), zy = level(position.xy + vec2(0.0, e), position.z, w, i);
        vP = vec3(position.xy, z); vN = normalize(vec3(z - zx, z - zy, e)); gl_Position = projectionMatrix * viewMatrix * vec4(vP, 1.0); }`,
    fragmentShader: /* glsl */`${skyCode} ${mirrorCode} uniform vec3 uLight; varying vec3 vP, vN; varying float vWhite, vInside;
      float cells(vec2 p) { vec2 id = floor(p), f = p - id; float a = 9.0, b = 9.0; for (int x = -1; x < 2; x++) for (int y = -1; y < 2; y++) { vec2 o = vec2(x, y), r = textureLod(uNoise, (id + o + 0.5) / 256.0, 0.0).rg; float d = length(o + r - f); if (d < a) { b = a; a = d; } else b = min(b, d); } return b - a; }
      void main() {
        vec3 ray = vP - cameraPosition; float far = length(ray), s = sin(uTime * 1.15 - 0.9); ray /= far; vec2 q = vP.xy + vec2(0.35 * s, 0.0), bent = q + (vec2(fbm(q * 1.3, 5), fbm(q.yx * 1.3 + 9.0, 5)) - 0.5) * 1.1;
        float bubbles = fbm(q * 5.0, 6), lace = (0.26 - cells(bent * 2.2)) * 1.5 + (bubbles - 0.5) * 1.3, cover = smoothstep(0.30, 0.62, vWhite * 1.25 + lace - 0.42);
        float near = exp(-far * 0.03), e = 0.03 + far * 0.001; vec2 w = q * 2.6 + uTime * 0.25; float h = fbm(w, 4); vec2 ripple = vec2(fbm(w + vec2(e * 2.6, 0.0), 4) - h, fbm(w + vec2(0.0, e * 2.6), 4) - h) / e * 0.022;
        vec3 N = normalize(vN + vec3(-ripple, 0.0) + vec3(dFdx(cover), dFdy(cover), 0.0) * 0.4 * near); float facing = max(dot(-ray, N), 0.03), F = 0.02 + 0.98 * pow(1.0 - facing, 5.0);
        vec3 image = mirrored(vP, N.xy * vec2(0.10, 0.18), 0.004), open = skyAt(normalize(reflect(ray, N) * vec3(1.0, 1.0, 0.0) + vec3(0.0, 0.0, abs(reflect(ray, N).z) + 0.02)), 4); image = mix(image, open, smoothstep(0.06, 0.28, length(N.xy)));
        vec3 H = normalize(uSun - ray), color = mix(vec3(0.010, 0.017, 0.020) + vec3(0.02, 0.05, 0.05) * smoothstep(0.1, 0.8, vP.z), image, F) + uLight * pow(max(dot(N, H), 0.0), 300.0) * 1.6;
        vec3 foam = 0.76 * (vec3(0.30, 0.31, 0.33) + uBand1 * 0.18 + uLight * 0.36 * max(dot(normalize(N + vec3(0.0, 0.0, 0.2)), uSun) * 0.8 + 0.12, 0.0)) * (0.62 + 0.6 * bubbles);
        color = mix(color, foam, cover); float body = smoothstep(0.0, 0.10, vInside) * smoothstep(-46.0, -37.0, vP.x);
        gl_FragColor = vec4(hazed(color, ray * far, far), body);
      }`,
  }));
  sheet.frustumCulled = false;
  sheet.renderOrder = 10;
  scene.add(water, sheet);

  const { body: walker, step } = traveler(), dark = contact(1.4, 1);
  scene.add(walker, dark);
  marks.push(dark);
  walker.traverse(part => { part.castShadow = true; });
  sand.receiveShadow = true;
  const sun = new DirectionalLight(rgb([1, 0.70, 0.45]), 3.4);
  sun.position.copy(heading(10, -24)).multiplyScalar(40).add(new Vector3(8, 20, 0));
  sun.target.position.set(8, 20, 0);
  sun.castShadow = true;
  sun.shadow.mapSize.set(1024, 1024);
  Object.assign(sun.shadow.camera, { left: -14, right: 14, top: 14, bottom: -14, near: 1, far: 90 });
  sun.shadow.bias = -0.0008;
  scene.add(sun, sun.target);
  return { scene, sky, mirror, exposure: 1.3, bloom: 0.12, ambient: 1.1, update(t, _, f) {
    sky.uTime.value = t;
    // They walk on up the beach as the page scrolls.
    const y = 24 + 13 * f, x = 7.4 + 0.5 * f;
    walker.position.set(x, y, beach(x, y));
    dark.position.set(x, y, beach(x, y) + 0.012);
    step(y / 1.45 * Math.PI, Math.min(1, f * 20) * Math.min(1, (1 - f) * 20));
  } };
}
