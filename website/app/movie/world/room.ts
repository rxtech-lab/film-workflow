import { Group, InstancedMesh, Matrix4, Mesh, type MeshStandardMaterial, Object3D, PlaneGeometry, RectAreaLight, Scene, SpotLight, type Texture, Vector3, Vector4 } from "three";
import { RectAreaLightUniformsLib } from "three/addons/lights/RectAreaLightUniformsLib.js";
import type { Shot } from "../cues";
import { clamp, mix, ramp, scatter } from "../stage";
import { Mirror, mirrorCode, type Place } from "./engine";
import { detailed, lit, matte } from "./materials";
import { boulder, box, car, contact, lathe, lighthouse, put, rod, studio, traveler } from "./models";
import { airScreen, bigScreen, castAt, deskScreens, micAt, second, tile } from "./poses";
import { rgb } from "./sky";

export const places = ["coast", "shore", "road", "rain", "beacon"] as const satisfies readonly Shot[];
export type PlaceName = (typeof places)[number];
/** A live picture of each place, and the exposure it is meant to be seen at. */
export type Feeds = Record<PlaceName, { texture: Texture; exposure: number }>;

const EXPOSURE = 1.35;
/** What to keep when a picture is cropped, across its width. */
const middles: Record<PlaceName, number> = { coast: 0.62, shore: 0.55, road: 0.52, rain: 0.52, beacon: 0.62 };

/** A lit picture behind glass. */
class Screen {
  readonly mesh: Mesh;
  private uniforms = { uFeed: { value: null as Texture | null }, uCrop: { value: new Vector4(0, 0, 1, 1) }, uPower: { value: 1 } };
  constructor(private feeds: Feeds) {
    const glass = detailed(matte([0.004, 0.004, 0.005], 0.09), "totalEmissiveRadiance = min(texture2D(uFeed, uCrop.xy + vAt * uCrop.zw).rgb, vec3(30.0)) * uPower;", this.uniforms, undefined, "uniform sampler2D uFeed; uniform vec4 uCrop; uniform float uPower;");
    glass.envMapIntensity = 0.25;
    this.mesh = new Mesh(new PlaneGeometry(1, 1), glass);
  }
  show(name: PlaceName, width: number, height: number, on = 1) {
    const ratio = width / height / (16 / 9), w = Math.min(1, ratio), h = Math.min(1, 1 / ratio), { texture, exposure } = this.feeds[name];
    this.mesh.scale.set(width, height, 1);
    this.uniforms.uFeed.value = texture;
    this.uniforms.uCrop.value.set(Math.min(1 - w, Math.max(0, middles[name] - w / 2)), (1 - h) / 2, w, h);
    this.uniforms.uPower.value = exposure / EXPOSURE * on;
  }
}

/** The room itself: a dark polished table, a wall washed with warm light, and soft lamps. */
function shell() {
  RectAreaLightUniformsLib.init();
  const scene = new Scene(), steel = detailed(matte([0.050, 0.051, 0.056], 0.32, 0.9), "roughnessFactor = mix(0.24, 0.44, solid(vLocal * 9.0, W, 5));"), unseen: Object3D[] = [], mirror = new Mirror(0, () => unseen);
  const table = new Mesh(new PlaneGeometry(40, 16), detailed(matte([0.012, 0.011, 0.011], 0.34), `
    float wear = fbm(P.xy * 2.1, 6), grain = fbm(P.xy * vec2(3.0, 42.0), 4), facing = max(dot(normalize(cameraPosition - P), vec3(0.0, 0.0, 1.0)), 0.0); diffuseColor.rgb *= 0.6 + 0.9 * grain; roughnessFactor = 0.42 + 0.2 * wear;
    totalEmissiveRadiance += mirrored(P, (vec2(grain, wear) - 0.5) * 0.004, 0.004 + 0.020 * smoothstep(0.35, 0.70, wear)) * (0.045 + 0.75 * pow(1.0 - facing, 5.0));`, mirror.uniforms, undefined, mirrorCode));
  const wall = new Mesh(new PlaneGeometry(40, 14), detailed(matte([0.034, 0.030, 0.029], 0.85), "float rough = fbm(P.xz * 1.6, 7); diffuseColor.rgb *= 0.7 + 0.6 * rough; normal = raise(normal, V, rough * 0.10, 1.0);"));
  wall.position.set(0, 5.4, 6);
  wall.rotation.x = Math.PI / 2;
  table.receiveShadow = true;
  unseen.push(table);
  const area = (at: readonly [number, number, number], to: readonly [number, number, number], width: number, height: number, power: number, color: readonly [number, number, number]) => {
    const lamp = new RectAreaLight(rgb(color), power, width, height);
    lamp.position.set(...at);
    lamp.lookAt(...to);
    scene.add(lamp);
  };
  area([-5.5, 1.5, 4.2], [-0.5, 0, 0], 0.6, 5, 11, [0.55, 0.72, 1]);
  area([5.5, 2.2, 3.4], [1, -0.4, 0], 0.5, 4, 10, [1, 0.66, 0.40]);
  area([0, 4.5, 0.25], [0, 5.4, 2.4], 9, 0.3, 10, [1, 0.50, 0.22]);
  const key = new SpotLight(rgb([1, 0.88, 0.74]), 130, 24, 0.62, 0.9, 2);
  key.position.set(-3.6, -4.2, 7.4);
  key.castShadow = true;
  key.shadow.mapSize.set(2048, 2048);
  key.shadow.radius = 5;
  key.shadow.normalBias = 0.02;
  scene.add(table, wall, key, key.target);
  const monitor = (width: number, middle: Vector3, feeds: Feeds, stand = false) => {
    const h = width * 9 / 16, low = middle.z - h / 2, screen = new Screen(feeds);
    screen.mesh.rotation.x = Math.PI / 2;
    put(screen.mesh, [middle.x, middle.y, middle.z], scene);
    scene.add(box([width + 0.12, 0.10, h + 0.12], [middle.x, middle.y + 0.056, middle.z], steel, 0.03));
    if (stand) scene.add(box([0.5, 0.12, low + 0.08], [middle.x, middle.y + 0.18, low / 2], steel), box([1.7, 0.75, 0.035], [middle.x, middle.y + 0.15, 0.0175], steel, 0.012));
    return { screen, width, height: h };
  };
  const look = { scene, mirror, exposure: EXPOSURE, bloom: 0.13, ambient: 0.9, studio: studio([[[-5.5, 1.5, 4.2], 2.2, [3.2, 4.2, 6]], [[5.5, 2.2, 3.4], 2, [5, 3.3, 2]], [[-3, -6, 7], 2.5, [3, 2.7, 2.3]]], [0.012, 0.014, 0.018]) };
  return { scene, steel, unseen, monitor, look };
}
const hide = (object: Object3D, hidden: boolean) => { object.visible = !hidden; };

/** One table for the storyboard, the ruler and the timeline, and then for its sound. */
export async function cutting(tall: boolean, feeds: Feeds): Promise<{ edit: Place; sound: Place }> {
  const { scene, steel, unseen, monitor, look } = shell(), big = monitor(bigScreen.width, bigScreen.middle, feeds, true);
  const brass = matte([0.50, 0.30, 0.10], 0.27, 1), glowing = lit([1, 0.50, 0.07], 11), etched = lit([1, 0.9, 0.75], 0.35);

  const tiles = places.map(name => {
    const group = new Group(), body = box([1, 1, 1], [0, 0, 0], steel, 0.02), screen = new Screen(feeds), shade = contact(1, 1, 0.8);
    screen.mesh.position.z = 0.0665;
    group.add(body, screen.mesh);
    group.rotation.order = "ZYX";
    body.castShadow = true;
    unseen.push(shade);
    scene.add(group, shade);
    return { name, group, body, screen, shade };
  });
  const lay = (f: number) => tiles.forEach(({ name, group, body, screen, shade }, i) => {
    const { middle, width, height, tilt, turn } = tile(i, f, tall), flat = Math.cos(tilt), low = middle.z - height / 2 * Math.sin(tilt);
    group.position.copy(middle);
    group.rotation.set(tilt, 0, turn);
    body.scale.set(width, height, 0.13);
    screen.show(name, width - 0.05, height - 0.05);
    shade.position.set(middle.x, middle.y, 0.004);
    shade.rotation.z = turn;
    shade.scale.set(width * 1.12, mix(0.5, height * 1.16, flat), 1);
    shade.visible = low < 0.35;
  });

  const marks = Array.from({ length: 22 }, (_, s) => { const long = s % 5 === 0; return box([0.012, long ? 0.2 : 0.1, 0.012], [second(s), long ? 0.77 : 0.72, 0.006], etched, 0.002); });
  const captions = ([[0.5, 2.6], [4.4, 1.9], [7.6, 3.4], [12.4, 2], [15.6, 3.6]] as const).map(([from, long]) => box([long * 0.4, 0.2, 0.075], [second(from + long / 2), 0.78, 0.0375], brass));
  const playhead = new Group();
  playhead.add(box([0.016, 2.72, 0.016], [0, -0.36, 0.168], glowing, 0.006), box([0.016, 0.016, 0.52], [0, 1, 0.27], glowing, 0.006), box([0.11, 0.05, 0.10], [0, 1, 0.56], glowing));
  scene.add(...marks, ...captions, playhead);

  // Sound, as bars of frosted glass and resin.
  const count = 92, step = 8 / count, glass = (color: readonly [number, number, number], emit: readonly [number, number, number], power: number) => { const m = matte(color, 0.2); m.emissive = rgb(emit); m.emissiveIntensity = power; return m; };
  const lanes = ([["voice", -0.78, glass([0.80, 0.77, 0.70], [1, 0.93, 0.82], 0.05)], ["music", -1.13, glass([0.85, 0.34, 0.03], [1, 0.36, 0.02], 0.12)], ["air", -1.48, glass([0.05, 0.36, 0.36], [0.05, 0.55, 0.52], 0.07)]] as const).map(([lane, y, material], n) => {
    const rail = box([8.1, 0.3, 0.03], [second(10), y, 0.015], steel, 0.008), bars = new InstancedMesh(box([step * 0.62, 0.21, 1], [0, 0, 0], material, 0.012).geometry, material as MeshStandardMaterial, count);
    bars.castShadow = true;
    bars.frustumCulled = false;
    scene.add(rail, bars);
    const heights = Array.from({ length: count }, (_, i) => {
      const p = i / count * 20, r = scatter(i, 31 + n);
      const h = lane === "voice" ? Math.max(0, Math.sin(p * 1.25 + 0.4)) ** 0.5 * (0.35 + 0.65 * Math.abs(Math.sin(p * 5.3 + 1))) * 0.24 : lane === "music" ? (0.35 + 0.45 * Math.abs(Math.sin(p * 0.9)) + 0.2 * Math.sin(p * 2.7)) * 0.25 : (0.16 + 0.35 * scatter(i, 77) * (0.6 + 0.4 * Math.sin(p * 0.5))) * 0.26;
      return Math.max(0.022, h * (0.82 + 0.36 * r));
    });
    return { y, rail, bars, heights };
  });
  const matrix = new Matrix4();
  const play = (t: number, up: number, head: number, lively: number) => lanes.forEach(({ y, rail, bars, heights }, n) => {
    rail.visible = bars.visible = up > 0;
    if (up <= 0) return;
    // The rail runs out from the left. Behind it a swell travels along the lane, and each bar springs up as it passes.
    const laid = Math.max(0.001, ramp(up, n * 0.1, 0.42 + n * 0.1));
    rail.scale.x = laid;
    rail.position.x = second(10) - 4.05 * (1 - laid);
    heights.forEach((h, i) => {
      const p = i / count * 20, near = Math.exp(-(((p - head) / 0.9) ** 2)) * lively, q = clamp((up - 0.04 - n * 0.1 - i / count * 0.5) / 0.26);
      const sprung = 1 + 2.9 * (q - 1) ** 3 + 1.9 * (q - 1) ** 2, swell = 0.2 * Math.sin(Math.PI * q) ** 2 * (0.7 + 0.3 * scatter(i, 53 + n));
      const high = Math.max(0.0004, h * sprung * (1 + near * (0.45 + 0.5 * Math.sin(t * 13 + 6.28 * scatter(i, n)))) + swell);
      bars.setMatrixAt(i, matrix.makeScale(Math.max(0.001, ramp(q, 0, 0.3)), 1, high).setPosition(second(0) + (i + 0.5) * step, y, 0.03 + high / 2));
    });
    bars.instanceMatrix.needsUpdate = true;
  });

  // The cast, as miniatures on the table.
  const { body: figure } = traveler(), tower = new Group(), saloon = car(5, 1.4), size = tall ? 0.76 : 1;
  const model = lighthouse(matte([0.72, 0.70, 0.66], 0.5), matte([0.34, 0.03, 0.018], 0.45), matte([0.03, 0.03, 0.033], 0.5), lit([1, 0.63, 0.27], 9), lit([1, 0.52, 0.19], 2)), stone = new Mesh(boulder(3, 4), matte([0.085, 0.080, 0.075], 0.85));
  model.scale.setScalar(0.29);
  model.position.z = 0.9;
  stone.scale.set(2.7, 2.1, 1.5);
  stone.position.set(0.4, 0, 0.35);
  tower.add(model, stone);
  const cast = castAt(tall).map((home, i) => {
    const [object, scale, turned, wide] = ([[figure, 0.50, -0.35, 0.5], [tower, 0.135, 0.4, 0.9], [saloon, 0.30, -2.62, 1.5]] as const)[i], shade = contact(wide * size, (i === 2 ? 1.1 : wide * 0.8) * size, 0.8);
    object.scale.setScalar(scale * size);
    object.traverse(part => { part.castShadow = true; });
    unseen.push(shade);
    scene.add(object, shade);
    return { object, home, turned, shade };
  });
  const people = (f: number, away: number) => cast.forEach(({ object, home, turned, shade }, i) => {
    hide(object, away >= 1);
    hide(shade, away >= 1);
    object.position.set(home.x * (1 + 0.8 * away), home.y - 7.5 * away, 0);
    object.rotation.z = turned + (f - 50) * 0.012;
    shade.position.set(object.position.x, object.position.y, 0.005);
    shade.rotation.z = i === 2 ? object.rotation.z : 0;
  });

  const edit: Place = {
    ...look,
    update(t, _, f) {
      lay(f);
      people(f, ramp(f, 72, 98));
      const up = clamp((f - 118) / 34), head = mix(1, 5.6, ramp(f, 122, 170)), on = ramp(f, 104, 126);
      play(t, up, head, ramp(f, 118, 142));
      marks.forEach((mark, k) => { const p = ramp(f, 92 + k * 0.6, 100 + k * 0.6); hide(mark, p <= 0); mark.scale.y = Math.max(0.001, p); });
      captions.forEach((caption, i) => { const p = ramp(f, 124 + i * 3, 134 + i * 3); hide(caption, p <= 0); caption.scale.x = Math.max(0.001, p); });
      hide(playhead, f < 110);
      playhead.position.x = second(head);
      playhead.scale.z = Math.max(0.02, on);
      big.screen.show(head < 4 ? "coast" : "shore", big.width, big.height, on);
    },
  };
  const sound: Place = {
    ...look,
    update(t, _, f) {
      const head = mix(9.6, 13.4, f / 39);
      lay(191);
      people(f, 1);
      play(t, 1, head, 1);
      marks.forEach(mark => hide(mark, true));
      captions.forEach(caption => { hide(caption, false); caption.scale.x = 1; });
      hide(playhead, false);
      playhead.position.x = second(head);
      playhead.scale.z = 1;
      big.screen.show("rain", big.width, big.height);
    },
  };
  return { edit, sound };
}

const cuts = [[0, "beacon"], [34, "road"], [50, "coast"], [64, "beacon"]] as const, sources = ["coast", "beacon", "road", "rain"] as const;

/** The live desk: a program, a preview, four sources, a switcher and a microphone. */
export async function live(tall: boolean, feeds: Feeds): Promise<Place> {
  const { scene, steel, monitor, look } = shell(), air = airScreen(tall), program = monitor(air.width, air.middle, feeds), [first, ...rest] = deskScreens(tall).map(({ width, middle }) => monitor(width, middle, feeds));
  const red = lit([1, 0.035, 0.015], 5), amber = lit([1, 0.46, 0.06], 2.2), soft = lit([1, 0.90, 0.75], 0.45), unlit = matte([0.10, 0.10, 0.105], 0.45), brass = matte([0.50, 0.30, 0.10], 0.27, 1);
  scene.add(box([0.55, 0.05, 0.05], [air.middle.x, air.middle.y - 0.02, air.middle.z + air.width * 9 / 32 + 0.11], red));

  // The switcher: a sloped panel of keys with a fader.
  const desk = new Group(), keys: { row: number; k: number; key: Mesh }[] = [], fader = box([0.34, 0.10, 0.16], [1.12, 0, 0.24], matte([0.45, 0.45, 0.45], 0.3, 1), 0.03);
  desk.add(box([3, 1.15, 0.16], [0, 0, 0.08], steel, 0.04), box([0.05, 0.70, 0.02], [1.12, 0, 0.165], unlit, 0.004), fader);
  for (let row = 0; row < 3; row++) for (let k = 0; k < 9; k++) {
    const key = box([0.19, 0.19, 0.07], [-1.24 + k * 0.235, -0.30 + row * 0.27, 0.19], [[1, 7], [2, 3], [2, 6]].some(([a, b]) => a === row && b === k) ? soft : unlit, 0.018);
    desk.add(key);
    keys.push({ row, k, key });
  }
  put(desk, tall ? [0.1, 0, 0.10] : [0.75, -0.2, 0.12], scene).rotation.set(11 * Math.PI / 180, 0, -7 * Math.PI / 180);

  // A microphone on its arm.
  const grille = detailed(matte([0.14, 0.14, 0.14], 0.35, 1), "vec2 g = vec2(atan(vLocal.y, vLocal.x) * 7.0, vLocal.z * 42.0) * vec2(1.0, 1.0); vec2 c = abs(fract(g * 1.4) - 0.5); float wire = smoothstep(0.30, 0.42, max(c.x, c.y)); diffuseColor.rgb *= mix(0.06, 1.0, wire); normal = raise(normal, V, wire * 0.006, 1.0);"), mic = new Group(), at = micAt(tall);
  mic.add(lathe([[0.17, 0.02], [0.17, 0.25], [0.155, 0.33], [0.10, 0.385], [0, 0.40]], grille, 64, 3), lathe([[0, -0.43], [0.12, -0.42], [0.150, -0.36], [0.165, -0.06], [0.182, -0.04], [0.182, 0], [0.178, 0.03]], steel, 64), lathe([[0.184, -0.038], [0.188, -0.03], [0.188, -0.015], [0.184, -0.005]], brass, 64));
  put(mic, [at.x, at.y, at.z], scene).rotation.set(16 * Math.PI / 180, 38 * Math.PI / 180, 0);
  const arm = (x: number, y: number, z: number) => [at.x + x, at.y + y, at.z + z] as const;
  scene.add(rod(arm(-0.22, 0.05, -0.30), arm(-1.5, 0.5, 0.55), 0.032, steel, 20), rod(arm(-1.5, 0.5, 0.55), arm(-2.3, 0.9, -1.4), 0.032, steel, 20));
  for (const group of [desk, mic]) group.traverse(part => { part.castShadow = part.receiveShadow = true; });

  return {
    ...look,
    update(_, __, f) {
      const k = cuts.findLastIndex(([from]) => f >= from), shot = cuts[Math.max(0, k)][1], [soon, ahead] = cuts[Math.min(k + 1, 3)];
      program.screen.show(shot, program.width, program.height);
      first.screen.show(ahead, first.width, first.height, 0.85);
      rest.forEach(({ screen, width, height }, i) => screen.show(sources[i], width, height, 0.85));
      fader.position.y = mix(-0.26, 0.26, k % 2 + (k === 3 ? 0 : ramp(f, soon - 4, soon) * (1 - 2 * (k % 2))));
      for (const { row, k: c, key } of keys) if (row < 2) {
        const on = c === sources.indexOf(row ? shot : ahead) * 2;
        key.material = on ? row ? red : amber : row === 1 && c === 7 ? soft : unlit;
      }
    },
  };
}
