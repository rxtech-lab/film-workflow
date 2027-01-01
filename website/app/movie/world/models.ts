import { AdditiveBlending, BufferAttribute, BufferGeometry, Color, CylinderGeometry, DoubleSide, Group, IcosahedronGeometry, type Material, Mesh, MeshBasicMaterial, MultiplyBlending, PlaneGeometry, Scene, ShaderMaterial, SphereGeometry, Vector3 } from "three";
import { RoundedBoxGeometry } from "three/addons/geometries/RoundedBoxGeometry.js";
import { toCreasedNormals } from "three/addons/utils/BufferGeometryUtils.js";
import { lacquer, lit, matte } from "./materials";
import { fbm, seeded } from "./noise";

type Spot = readonly [number, number, number];
export function put<T extends Mesh | Group>(object: T, [x, y, z]: Spot, parent?: Group | { add(o: T): unknown }) {
  object.position.set(x, y, z);
  parent?.add(object);
  return object;
}

/** A profile of (radius, height) points turned about the z axis. */
export function lathe(profile: readonly (readonly [number, number])[], material: Material, sides = 64, crease = 0.6) {
  const at: number[] = [], index: number[] = [];
  for (const [r, z] of profile) for (let k = 0; k <= sides; k++) at.push(r * Math.cos(k / sides * 2 * Math.PI), r * Math.sin(k / sides * 2 * Math.PI), z);
  for (let i = 0; i < profile.length - 1; i++) for (let k = 0; k < sides; k++) {
    const a = i * (sides + 1) + k, b = a + 1, c = a + sides + 1, d = c + 1;
    index.push(a, b, d, a, d, c);
  }
  return new Mesh(creased(at, index, crease), material);
}
function creased(at: number[], index: number[], crease: number) {
  const geometry = new BufferGeometry();
  geometry.setAttribute("position", new BufferAttribute(new Float32Array(at), 3));
  geometry.setIndex(index);
  return toCreasedNormals(geometry, crease);
}

/** A closed hull through (x, half width, bottom, top) stations, with rounded-square sections. */
function loft(stations: readonly (readonly number[])[], material: Material, power: number, sides = 40) {
  const at: number[] = [], index: number[] = [], round = (n: number) => Math.sign(n) * Math.abs(n) ** (2 / power);
  for (const [x, w, low, high] of stations) for (let k = 0; k <= sides; k++) {
    const a = k / sides * 2 * Math.PI;
    at.push(x, w * round(Math.cos(a)), (low + high) / 2 + (high - low) / 2 * round(Math.sin(a)));
  }
  const row = sides + 1, last = stations.length - 1;
  for (let i = 0; i < last; i++) for (let k = 0; k < sides; k++) { const a = i * row + k; index.push(a, a + 1, a + row + 1, a, a + row + 1, a + row); }
  for (let k = 1; k < sides - 1; k++) index.push(0, k + 1, k, last * row, last * row + k, last * row + k + 1);
  return new Mesh(creased(at, index, 0.5), material);
}
/** Smooth stations through a few hand-set ones. */
function curve(points: readonly (readonly number[])[], count = 32) {
  const from = points[0][0], to = points[points.length - 1][0];
  const at = (x: number, k: number) => {
    const next = Math.max(1, points.findIndex(p => p[0] >= x)), a = points[next - 1], b = points[next];
    return a[k] + (b[k] - a[k]) * Math.min(1, Math.max(0, (x - a[0]) / (b[0] - a[0])));
  };
  const step = (to - from) / (count - 1), weights = [0.12, 0.22, 0.32, 0.22, 0.12];
  return Array.from({ length: count }, (_, i) => {
    const x = from + i * step;
    return [x, ...[1, 2, 3].map(k => weights.reduce((sum, w, j) => sum + w * at(Math.min(to, Math.max(from, x + (j - 2) * step)), k), 0))];
  });
}

export function rod(a: Spot, b: Spot, radius: number, material: Material, sides = 10) {
  const from = new Vector3(...a), to = new Vector3(...b), mesh = new Mesh(new CylinderGeometry(radius, radius, from.distanceTo(to), sides), material);
  mesh.position.copy(from).lerp(to, 0.5);
  mesh.quaternion.setFromUnitVectors(new Vector3(0, 1, 0), to.sub(from).normalize());
  return mesh;
}
export function box(size: Spot, at: Spot, material: Material, radius = 0.02) {
  const mesh = new Mesh(new RoundedBoxGeometry(...size, 3, Math.min(radius, ...size.map(n => n / 2.01))), material);
  mesh.position.set(...at);
  return mesh;
}

/** A shaft of light in the mist, along z from the lamp. */
export function shaft(near: number, far: number, length: number, color = "1.0, 0.76, 0.46") {
  const mesh = lathe([[near, 0], [far, length]], new ShaderMaterial({
    transparent: true, depthWrite: false, side: DoubleSide, blending: AdditiveBlending, uniforms: { uPower: { value: 1 } },
    vertexShader: "varying vec3 vN, vV; varying float vFar; void main() { vec4 p = modelViewMatrix * vec4(position, 1.0); vN = normalize(normalMatrix * vec3(position.xy, 0.0)); vV = p.xyz; vFar = position.z; gl_Position = projectionMatrix * p; }",
    fragmentShader: `uniform float uPower; varying vec3 vN, vV; varying float vFar; void main() { float core = abs(dot(normalize(vN), normalize(vV))), along = vFar / ${length.toFixed(2)}; gl_FragColor = vec4(vec3(${color}) * uPower * pow(core, 4.0) * (1.0 - smoothstep(0.45, 1.0, along)) / (1.0 + along * 10.0), 1.0); }`,
  }), 48, 3);
  mesh.renderOrder = 200;
  return mesh;
}
/** The glare of a lamp shining straight at the camera. `update` has to turn it to face the camera. */
export function glare(size: number, color = "1.0, 0.76, 0.46") {
  const mesh = new Mesh(new PlaneGeometry(size, size), new ShaderMaterial({
    transparent: true, depthWrite: false, depthTest: false, blending: AdditiveBlending, uniforms: { uPower: { value: 0 } },
    vertexShader: "varying vec2 vUv; void main() { vUv = uv * 2.0 - 1.0; gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0); }",
    fragmentShader: `uniform float uPower; varying vec2 vUv; void main() {
      float r = length(vUv), a = atan(vUv.y, vUv.x + 1e-5), rays = 0.5 + 0.5 * sin(a * 9.0 + 1.3) * sin(a * 14.0 + 0.4), edge = pow(max(1.0 - r, 0.0), 2.0);
      float core = exp(-r * r * 900.0) * 30.0, halo = 0.10 / (0.05 + r) * (0.75 + 0.5 * rays), streak = exp(-abs(vUv.y) * 90.0) * exp(-abs(vUv.x) * 4.0) * 1.2;
      gl_FragColor = vec4((vec3(${color}) * (halo + streak) + vec3(1.0, 0.93, 0.80) * core) * edge * uPower, 1.0); }`,
  }));
  mesh.renderOrder = 210;
  return mesh;
}
export const setPower = (mesh: Mesh, power: number) => { (mesh.material as ShaderMaterial).uniforms.uPower.value = power; };

/** The dark patch under something standing on a surface. */
export function contact(width: number, depth: number, strength = 0.85) {
  const mesh = new Mesh(new PlaneGeometry(width, depth), new ShaderMaterial({
    transparent: true, depthWrite: false, blending: MultiplyBlending, premultipliedAlpha: true, polygonOffset: true, polygonOffsetFactor: -2,
    vertexShader: "varying vec2 vUv; void main() { vUv = uv * 2.0 - 1.0; gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0); }",
    fragmentShader: `varying vec2 vUv; void main() { vec2 q = abs(vUv); float d = length(max(q - 0.45, 0.0)) / 0.55; gl_FragColor = vec4(vec3(1.0 - ${strength.toFixed(2)} * pow(1.0 - min(d, 1.0), 1.6)), 1.0); }`,
  }));
  mesh.renderOrder = 20;
  return mesh;
}

/** Broken rock: a ball, pushed about and sheared flat on several sides. */
export function boulder(seed: number, detail = 5) {
  const next = seeded(seed * 31 + 5), geometry = new IcosahedronGeometry(1, detail * 3), at = geometry.attributes.position, p = new Vector3();
  const cuts = Array.from({ length: 9 }, () => ({ axis: new Vector3(next() - 0.5, next() - 0.5, next() - 0.5).normalize(), depth: 0.62 + 0.3 * next() }));
  for (let i = 0; i < at.count; i++) {
    p.fromBufferAttribute(at, i).normalize();
    let push = 0.62 + 0.75 * fbm((p.x + p.z * 0.7) * 1.1 + seed * 9.7, (p.y - p.z * 0.6) * 1.1, 60 + seed, 5, true);
    for (const { axis, depth } of cuts) { const along = push * p.dot(axis); if (along > depth) push *= depth / along; }
    at.setXYZ(i, p.x * push, p.y * push * 0.85, p.z * push * 0.7);
  }
  return toCreasedNormals(geometry, 0.45);
}

/** An old four-door saloon, 4.5 m long, facing +x with its wheels on z = 0. */
export function car(headlights = 14, taillights = 5) {
  const all = new Group(), paint = lacquer([0.55, 0.53, 0.47], 0.28), glass = lacquer([0.010, 0.012, 0.014], 0.06), rubber = matte([0.012, 0.012, 0.012], 0.85), chrome = matte([0.62, 0.62, 0.62], 0.2, 1), black = matte([0.01, 0.01, 0.01], 0.5);
  const front = lit([1, 0.83, 0.58], headlights), rear = lit([1, 0.035, 0.015], taillights), half = Math.PI / 2;
  all.add(loft(curve([[-2.26, 0.7, 0.4, 0.72], [-2.16, 0.8, 0.3, 0.9], [-1.5, 0.86, 0.24, 0.97], [0, 0.87, 0.22, 0.94], [0.9, 0.87, 0.22, 0.93], [1.7, 0.84, 0.25, 0.84], [2.14, 0.78, 0.3, 0.74], [2.26, 0.68, 0.38, 0.62]]), paint, 5),
    loft(curve([[-1.66, 0.62, 0.8, 0.94], [-1.15, 0.7, 0.8, 1.3], [-0.75, 0.71, 0.8, 1.4], [0.1, 0.71, 0.8, 1.41], [0.45, 0.7, 0.8, 1.31], [1.05, 0.64, 0.8, 0.94]]), glass, 3.2),
    loft(curve([[-1.02, 0.56, 1.3, 1.36], [-0.75, 0.62, 1.32, 1.425], [0.1, 0.62, 1.33, 1.435], [0.32, 0.57, 1.31, 1.38]], 14), paint, 3));
  for (const s of [-1, 1]) {
    all.add(rod([-1.12, 0.6 * s, 1.33], [-1.66, 0.66 * s, 0.92], 0.03, paint), rod([0.36, 0.6 * s, 1.33], [1.02, 0.66 * s, 0.92], 0.03, paint), rod([-0.33, 0.675 * s, 1.34], [-0.3, 0.735 * s, 0.92], 0.03, paint), rod([-2.1, 0.875 * s, 0.56], [2, 0.86 * s, 0.56], 0.012, chrome));
    for (const x of [-1.36, 1.38]) {
      const tyre = put(lathe([[0, -0.1], [0.2, -0.11], [0.29, -0.1], [0.325, -0.06], [0.325, 0.06], [0.29, 0.1], [0.2, 0.11], [0, 0.1]], rubber, 36), [x, 0.8 * s, 0.325], all), hub = put(lathe([[0.195, 0], [0.17, 0.02], [0.08, 0.035], [0, 0.03]], chrome, 32), [x, 0.905 * s, 0.325], all);
      const arch = put(lathe([[0.385, 0], [0, 0.001]], black, 32), [x, 0.868 * s, 0.345], all);
      tyre.rotation.x = half;
      hub.rotation.x = arch.rotation.x = -half * s;
    }
    put(lathe([[0.115, -0.1], [0.115, 0.01], [0.1, 0.012]], chrome, 24), [2.225, 0.56 * s, 0.62], all).rotation.y = half;
    put(lathe([[0.1, 0.012], [0.06, 0.03], [0, 0.034]], front, 24), [2.225, 0.56 * s, 0.62], all).rotation.y = half;
    all.add(box([0.05, 0.3, 0.12], [-2.245, 0.53 * s, 0.68], rear));
  }
  all.add(box([0.07, 1.56, 0.09], [-2.3, 0, 0.4], chrome, 0.03), box([0.07, 1.56, 0.09], [2.3, 0, 0.4], chrome, 0.03), box([0.03, 0.72, 0.13], [2.25, 0, 0.6], black), box([0.02, 0.42, 0.11], [-2.3, 0, 0.53], matte([0.6, 0.6, 0.55], 0.5), 0.005));
  return all;
}

/** Someone in a long coat and a cap, facing +y. `step` swings the legs and arms along a stride. */
export function traveler() {
  const all = new Group(), coat = matte([0.075, 0.022, 0.014], 0.85), dark = matte([0.012, 0.012, 0.014], 0.8), skin = matte([0.32, 0.2, 0.15], 0.6);
  const limbs = [-1, 1].map(s => {
    const leg = put(new Group(), [0.08 * s, 0, 0.85], all), arm = put(new Group(), [0.21 * s, 0, 1.38], all);
    leg.add(rod([0.01 * s, 0, -0.85], [0, 0.01, 0], 0.065, dark, 14), box([0.1, 0.27, 0.09], [0.01 * s, 0.04, -0.805], dark, 0.03));
    arm.add(rod([0, 0, 0], [0.055 * s, -0.02, -0.34], 0.06, coat, 14), rod([0.055 * s, -0.02, -0.33], [0.05 * s, 0.03, -0.60], 0.052, coat, 14), put(new Mesh(new SphereGeometry(0.045, 14, 10), skin), [0.05 * s, 0.04, -0.63]));
    return { s, leg, arm };
  });
  const body = lathe([[0.27, 0.42], [0.265, 0.46], [0.225, 0.8], [0.185, 1.02], [0.205, 1.22], [0.225, 1.36], [0.17, 1.45], [0.075, 1.5], [0.07, 1.56], [0, 1.57]], coat, 48, 1);
  body.scale.y = 0.68;
  const head = put(new Mesh(new SphereGeometry(0.105, 28, 20), skin), [0, 0, 1.66], all);
  head.scale.set(0.86, 1, 1.14);
  all.add(body, put(lathe([[0.118, 0], [0.124, 0.06], [0.112, 0.13], [0.07, 0.175], [0, 0.185]], dark, 36), [0, 0, 1.67]));
  return {
    body: all,
    step(phase: number, stride = 1) { for (const { s, leg, arm } of limbs) { leg.rotation.x = Math.sin(phase) * 0.42 * s * stride; arm.rotation.x = -Math.sin(phase) * 0.34 * s * stride; } },
  };
}

/** The lighthouse and its lamp room, standing on z = 0. The lamp is 19.45 m up. */
export function lighthouse(white: Material, red: Material, iron: Material, glow: Material, window: Material) {
  const all = new Group(), radius = (z: number) => 2.75 - 0.95 * (z / 17) ** 0.8, wall = (low: number, high: number) => Array.from({ length: 10 }, (_, i) => { const z = low + (high - low) * i / 9; return [radius(z), z] as const; });
  all.add(lathe([[3.7, -1.5], [3.7, 0.55], [3.35, 0.7], [0, 0.7]], iron), lathe(wall(0.6, 6.2), white), lathe(wall(6.2, 10.6), red), lathe(wall(10.6, 17), white),
    lathe([[1.8, 16.2], [1.9, 16.6], [2.5, 17], [2.95, 17.05], [2.95, 17.3], [0, 17.3]], white), lathe([[1.62, 17.3], [1.62, 18.2], [1.72, 18.25], [1.72, 18.35], [0, 18.35]], red),
    lathe([[0, 20.6], [1.72, 20.6], [1.8, 20.72], [1.72, 20.85], [1.5, 21.25], [1.05, 21.8], [0.5, 22.15], [0.24, 22.25], [0.24, 22.6], [0.36, 22.75], [0.24, 22.95], [0, 23.1]], red), lathe([[0, 18.75], [0.34, 18.85], [0.5, 19.45], [0.34, 20.05], [0, 20.15]], glow, 24));
  for (let k = 0; k < 16; k++) {
    const c = Math.cos(k / 8 * Math.PI), s = Math.sin(k / 8 * Math.PI);
    all.add(rod([1.5 * c, 1.5 * s, 18.35], [1.5 * c, 1.5 * s, 20.6], 0.035, iron, 6), rod([2.82 * c, 2.82 * s, 17.3], [2.82 * c, 2.82 * s, 18.42], 0.028, iron, 6));
  }
  for (const z of [17.65, 18.05, 18.42]) all.add(lathe([[2.79, z], [2.85, z], [2.85, z + 0.05], [2.79, z + 0.05], [2.79, z]], iron));
  for (const [z, a, m] of [[4.2, -1.9, iron], [9, -1.1, window], [13.6, -1.2, iron]] as const) {
    const r = radius(z), pane = box([0.5, 0.16, 0.95], [r * Math.cos(a), r * Math.sin(a), z], m);
    pane.rotation.z = a + Math.PI / 2;
    all.add(pane);
  }
  return all;
}

/** Soft boxes in the dark, for the light and reflections of an indoor scene. */
export function studio(lights: readonly (readonly [at: Spot, size: number, color: Spot])[], around: Spot) {
  const scene = new Scene();
  scene.background = new Color(...around);
  for (const [at, size, color] of lights) {
    const panel = new Mesh(new PlaneGeometry(size, size), new MeshBasicMaterial({ color: new Color(...color), side: DoubleSide }));
    panel.position.set(...at);
    panel.lookAt(0, 0, 0);
    scene.add(panel);
  }
  return scene;
}
