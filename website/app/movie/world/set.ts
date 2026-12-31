import { Color, DirectionalLight, Fog, Group, Mesh, PlaneGeometry, PointLight, Scene } from "three";
import type { Place } from "./engine";
import { detailed, matte } from "./materials";
import { boulder, box, lathe, studio } from "./models";
import { partAt, type Part } from "./poses";
import { rgb } from "./sky";
import { ramp } from "../stage";

type Rgb = readonly [number, number, number];
/** Brushed paint over wood, so each block reads as a real object. */
const painted = (color: Rgb, roughness = 0.45, grain = 5) => detailed(matte(color, roughness), `
  vec3 Q = vLocal; float brush = solid(Q * vec3(1.0, 1.0, 0.12) * ${grain.toFixed(1)} * 2.0, W, 5), patchy = solid(Q * 1.1 + 4.0, W, 5), fade = exp(-far * 0.012);
  diffuseColor.rgb *= mix(0.70, 1.22, clamp((brush - 0.5) * 1.5 * fade + (patchy - 0.5) * 1.3 + 0.5, 0.0, 1.0)); roughnessFactor += (brush - 0.5) * 0.35; normal = raise(normal, V, brush * 0.035 * fade, 1.0);`);
const soft = (r: number, low: number, high: number, e = 0.05): [number, number][] => [[0, low], [r - e, low], [r - e * 0.3, low + e * 0.3], [r, low + e], [r, high - e], [r - e * 0.3, high - e * 0.3], [r - e, high], [0, high]];
const cone = (r: number, h: number, e = 0.05): [number, number][] => [[0, 0], [r - e, 0], [r, e * 0.6], [r - e * 0.4, e * 1.5], [e, h - e * 0.6], [0, h]];

/** The lighthouse again, as painted blocks that lower into place one by one. */
export async function set(): Promise<Place> {
  const scene = new Scene(), dark = new Color(0.010, 0.014, 0.022), white = painted([0.70, 0.71, 0.68]), red = painted([0.40, 0.060, 0.032], 0.38), moss = painted([0.085, 0.130, 0.055], 0.75), grey = painted([0.17, 0.20, 0.24], 0.78, 2);
  const glow = matte([0.9, 0.66, 0.25], 0.35), bulb = new PointLight(rgb([1, 0.70, 0.32]), 0, 30, 1.6);
  glow.emissive = rgb([1, 0.62, 0.22]);
  scene.background = dark;
  scene.fog = new Fog(dark, 26, 95);
  const ground = lathe(soft(1, -1.1, 0, 0.012), moss, 128), made: Record<Part, Mesh | Group> = {
    ground, rockA: new Mesh(boulder(2, 4), grey), rockB: new Mesh(boulder(5, 4), grey), tower: lathe(soft(0.78, 0, 6), white, 96), gallery: lathe(soft(1.12, 0, 0.2, 0.04), red, 96),
    lantern: lathe(soft(0.56, 0, 0.95, 0.03), glow, 64), roof: lathe(cone(0.86, 0.9), red, 96), house: box([2.7, 2, 1.5], [0, 0, 0], white, 0.05), eaves: lathe(cone(1.8, 0.9), red, 96),
  };
  ground.scale.set(6.2, 4.4, 1);
  made.rockA.scale.set(1.35, 1.25, 0.95);
  made.rockB.scale.set(1.1, 0.95, 0.8);
  for (const part of Object.values(made)) { part.castShadow = part.receiveShadow = true; scene.add(part); }
  const floor = new Mesh(new PlaneGeometry(400, 400), painted([0.012, 0.030, 0.044], 0.5, 0.6));
  floor.position.z = -1.07;
  floor.receiveShadow = true;
  const key = new DirectionalLight(rgb([1, 0.86, 0.70]), 3.6), rim = new DirectionalLight(rgb([0.52, 0.72, 1]), 2.2);
  key.position.set(-15, -15, 17);
  key.castShadow = true;
  key.shadow.mapSize.set(2048, 2048);
  Object.assign(key.shadow.camera, { left: -11, right: 11, top: 12, bottom: -9, near: 4, far: 60 });
  key.shadow.radius = 4;
  key.shadow.normalBias = 0.03;
  rim.position.set(17, 9, 10);
  scene.add(floor, key, rim, bulb);
  return {
    scene, exposure: 1.35, bloom: 0.12, ambient: 1, studio: studio([[[-15, -15, 17], 9, [7, 6, 4.9]], [[17, 5, 12], 7, [2.4, 3.4, 4.8]], [[2, 24, 9], 10, [0.8, 1.2, 1.9]]], [0.030, 0.038, 0.055]),
    update(t, _, f) {
      for (const [name, part] of Object.entries(made)) part.position.copy(partAt(name as Part, f));
      const on = ramp(f / 63, 0.80, 1.05);
      glow.emissiveIntensity = 0.2 + on * (7 + 0.5 * Math.sin(t * 2.3));
      bulb.intensity = 26 * on;
      bulb.position.copy(made.lantern.position).z += 0.5;
    },
  };
}
