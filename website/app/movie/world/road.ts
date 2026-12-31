import { BufferAttribute, BufferGeometry, Color, DirectionalLight, DoubleSide, InstancedMesh, Matrix4, Mesh, PointLight, Quaternion, Scene, SpotLight, Vector3 } from "three";
import type { Place } from "./engine";
import { detailed, matte } from "./materials";
import { boulder, car, contact, rod, setPower, shaft } from "./models";
import { breathe, fbm, seeded, smooth, span, terrain } from "./noise";
import { bend, carAt, climb } from "./poses";
import { dome, heading, rgb, skyUniforms, type SkyLook } from "./sky";

const dusk: SkyLook = {
  sun: [3, 28], bands: [[0.85, 0.52, 0.34], [0.56, 0.44, 0.42], [0.26, 0.33, 0.44], [0.13, 0.21, 0.34], [0.09, 0.16, 0.28]],
  halo: [0.40, 0.20, 0.10], core: [0, 0, 0], cloud: [0.11, 0.14, 0.19], warm: [0.40, 0.24, 0.20], rim: [1.3, 0.55, 0.24], cover: [0.44, 0.66], seed: [9.2, 3.3], haze: 0.0013,
};
function land(x: number, y: number) {
  const off = x - bend(y), away = Math.abs(off), ridge = (s: number, seed: number) => fbm(x / s + 3, y / s + 7, seed, 7, true);
  const left = off < -7 ? 0.33 * Math.min(120, -off - 7) * (0.55 + 0.9 * ridge(46, 3)) : 0;
  const right = off > 6 ? -0.42 * Math.min(46, off - 6) * (0.6 + 0.8 * fbm(x / 21, y / 21, 13, 4)) + (off > 84 ? 0.50 * (off - 84) * (0.3 + ridge(70, 17)) : 0) : 0;
  const far = y > 210 ? Math.min(330, y - 210) * 0.155 * (0.10 + 1.5 * ridge(105, 29)) : 0;
  const rough = away > 3.9 ? smooth((away - 3.9) / 7) * (2.6 * (fbm(x / 8, y / 8, 37, 6, true) - 0.5) + 0.5 * (fbm(x / 1.7, y / 1.7, 41, 4) - 0.5)) : 0;
  return climb(y) - 0.16 * smooth((away - 3.3) / 0.5) - 0.42 * Math.exp(-(((away - 5.2) / 0.9) ** 2)) + left + right + far + rough;
}

export async function road(): Promise<Place> {
  const sky = skyUniforms(dusk), scene = new Scene(), next = seeded(23), turned = new Quaternion(), up = new Vector3(0, 0, 1);
  const hill = detailed(matte([0.1, 0.1, 0.1], 0.86), `
    float big = fbm(P.xy * 0.10, 6), small = solid(P * 1.5, W, 7), tiny = solid(P * 9.0, W, 3), close = exp(-far * 0.03);
    vec3 stone = mix(mix(vec3(0.030, 0.030, 0.033), vec3(0.105, 0.100, 0.098), smoothstep(0.3, 0.5, small)), vec3(0.24, 0.23, 0.22), smoothstep(0.52, 0.72, small));
    vec3 grass = mix(mix(vec3(0.022, 0.024, 0.010), vec3(0.085, 0.072, 0.026), smoothstep(0.34, 0.5, small * 0.6 + big * 0.4)), vec3(0.19, 0.145, 0.060), smoothstep(0.5, 0.64, small * 0.6 + big * 0.4));
    float level = smoothstep(0.70, 0.86, W.z + (small - 0.5) * 0.5), snow = smoothstep(0.40, 0.62, (P.z + (big - 0.5) * 44.0) / 62.0) * smoothstep(0.45, 0.72, W.z);
    diffuseColor.rgb = mix(mix(stone, grass, level), vec3(0.60, 0.65, 0.72), snow) * (1.0 + (tiny - 0.5) * 1.3 * close); normal = raise(normal, V, small * 0.5 + tiny * 0.05 * close, 1.0);`, {}, sky);
  const side = [...span(3.3, 8, 26), ...span(8.4, 60, 100), ...span(62, 420, 70)], xs = [...side.map(x => -x).reverse(), ...span(-3, 3, 7), ...side];
  scene.add(dome(sky), new Mesh(await terrain(xs, [...span(-34, 60, 270), ...span(60.6, 150, 130), ...span(152, 760, 130)], land, undefined, bend), hill));

  const kinds = Array.from({ length: 5 }, (_, k) => ({ geometry: boulder(k + 40, 2), at: [] as Matrix4[] }));
  for (let placed = 0; placed < 700;) {
    const x = -58 + 108 * next(), y = -28 + 173 * next(), size = 0.10 + 1.3 * next() ** 5;
    if (Math.abs(x - bend(y)) < 4.6) continue;
    turned.set(next() - 0.5, next() - 0.5, next() - 0.5, next() - 0.5).normalize();
    kinds[placed++ % 5].at.push(new Matrix4().compose(new Vector3(x, y, land(x, y)), turned, new Vector3(size, size, size)));
  }
  for (const { geometry, at } of kinds) {
    const many = new InstancedMesh(geometry, hill, at.length);
    at.forEach((matrix, i) => many.setMatrixAt(i, matrix));
    scene.add(many);
  }

  // Tufts of dry grass beside the road.
  const straw = detailed(matte([1, 1, 1], 0.8), "", {}, sky), low = new Color(0.050, 0.046, 0.018), high = new Color(0.26, 0.20, 0.09), color = new Color();
  straw.side = DoubleSide;
  for (let kind = 0; kind < 4; kind++) {
    await breathe();
    const at: number[] = [];
    for (let i = 0; i < 26; i++) {
      const a = 6.28 * next(), r = 0.17 * next(), h = 0.22 + 0.36 * next(), lean = 0.05 + 0.27 * next(), c = Math.cos(a), s = Math.sin(a), x = r * c, y = r * s, w = 0.012;
      const p = (k: number, across: number, z: number) => [x + lean * k * c - s * w * across, y + lean * k * s + c * w * across, z];
      at.push(...p(0, -1, 0), ...p(0, 1, 0), ...p(0.4, 0.7, h * 0.6), ...p(0, -1, 0), ...p(0.4, 0.7, h * 0.6), ...p(0.4, -0.7, h * 0.6), ...p(0.4, -0.7, h * 0.6), ...p(0.4, 0.7, h * 0.6), ...p(1, 0, h));
    }
    const tuft = new BufferGeometry(), count = 1500;
    tuft.setAttribute("position", new BufferAttribute(new Float32Array(at), 3));
    // Grass takes the light of the ground it grows from.
    tuft.setAttribute("normal", new BufferAttribute(Float32Array.from(at, (_, i) => i % 3 === 2 ? 1 : 0), 3));
    const many = new InstancedMesh(tuft, straw, count);
    for (let i = 0; i < count; i++) {
      const y = -26 + 121 * next(), x = bend(y) + (next() < 0.6 ? -1 : 1) * (3.9 + 15 * next() ** 1.7), size = 0.6 + 0.9 * next();
      many.setMatrixAt(i, new Matrix4().compose(new Vector3(x, y, land(x, y) - 0.03), turned.setFromAxisAngle(up, 6.28 * next()), new Vector3(size, size, size)));
      many.setColorAt(i, color.copy(low).lerp(high, next() ** 1.4));
    }
    many.frustumCulled = false;
    scene.add(many);
  }

  // The road: worn lines, and pools that hold the sky.
  const strip = new BufferGeometry(), at: number[] = [], lanes: number[] = [], index: number[] = [], rows = 520, columns = 14;
  for (let j = 0; j <= rows; j++) for (let i = 0; i <= columns; i++) {
    const along = -34 + 264 * j / rows, across = -3.5 + 7 * i / columns, slope = (bend(along + 0.2) - bend(along - 0.2)) / 0.4, long = Math.hypot(1, slope), k = j * (columns + 1) + i;
    at.push(bend(along) + across / long, along - across * slope / long, climb(along) + 0.05 - 0.004 * across * across);
    lanes.push(across, along);
    if (j < rows && i < columns) index.push(k, k + 1, k + columns + 2, k, k + columns + 2, k + columns + 1);
  }
  strip.setAttribute("position", new BufferAttribute(new Float32Array(at), 3));
  strip.setAttribute("uv", new BufferAttribute(new Float32Array(lanes), 2));
  strip.setIndex(index);
  strip.computeVertexNormals();
  const tar = detailed(matte([0.03, 0.03, 0.03], 0.5), `
    float close = exp(-far * 0.07), chips = mix(0.5, fbm(P.xy * 24.0, 4), close), pools = fbm(P.xy * 0.42, 6), worn = smoothstep(0.34, 0.50, fbm(P.xy * 7.0, 6)), a = abs(vAt.x), soft = 0.008 + far * 0.0007;
    float middle = (1.0 - smoothstep(0.065 - soft, 0.065 + soft, a)) * step(mod(vAt.y + 400.0, 9.0), 4.0), edge = 1.0 - smoothstep(0.06 - soft, 0.06 + soft, abs(a - 3.05)), wet = 1.0 - smoothstep(0.40, 0.60, pools - 0.05 * exp(-pow((a - 1.6) / 0.35, 2.0)));
    diffuseColor.rgb = mix(mix(vec3(0.012, 0.012, 0.013), vec3(0.052, 0.051, 0.052), smoothstep(0.35, 0.65, chips)), vec3(0.55, 0.54, 0.50), max(middle, edge) * worn) * (1.0 - 0.45 * wet);
    roughnessFactor = 0.56 - 0.44 * wet; normal = raise(normal, V, chips * 0.010 * (1.0 - 0.92 * wet), 1.0);`, {}, sky);
  scene.add(new Mesh(strip, tar));
  const pole = detailed(matte([0.55, 0.53, 0.48], 0.6), "", {}, sky), band = detailed(matte([0.42, 0.06, 0.03], 0.5), "diffuseColor.rgb *= 1.0;", {}, sky);
  for (let y = -22; y < 160; y += 11) for (const s of [-4.15, 4.15]) {
    const x = bend(y) + s, z = climb(y);
    scene.add(rod([x, y, z - 0.5], [x, y, z + 1.05], 0.045, pole), rod([x, y, z + 0.78], [x, y, z + 0.94], 0.049, band));
  }

  const saloon = car(14, 1.6), shade = contact(5.6, 2.7, 0.9), beams = [0, 1].map(() => new SpotLight(rgb([1, 0.80, 0.52]), 1500, 90, 0.40, 0.8, 1.7)), shafts = [0, 1].map(() => shaft(0.09, 2.1, 13, "1.0, 0.80, 0.52")), tail = new PointLight(rgb([1, 0.05, 0.02]), 1.1, 14, 1.8);
  shade.position.z = 0.03;
  saloon.add(shade);
  scene.add(saloon, tail, ...beams, ...beams.map(beam => beam.target), ...shafts);
  const sun = new DirectionalLight(rgb([1, 0.56, 0.32]), 2.6);
  sun.position.copy(heading(11, 28)).multiplyScalar(100);
  scene.add(sun);
  const ahead = new Vector3(), right = new Vector3(), lamp = new Vector3();
  return {
    scene, sky, exposure: 1.22, bloom: 0.14, ambient: 0.9, still: true,
    /** The scroll drives the car up the pass, and the camera follows it. */
    update(t, _, f) {
      sky.uTime.value = t;
      const y = carAt(f), x = bend(y) + 1.65, z = climb(y) + 0.05;
      ahead.set(bend(y + 0.5) - bend(y - 0.5), 1, climb(y + 0.5) - climb(y - 0.5)).normalize();
      right.set(ahead.y, -ahead.x, 0);
      saloon.position.set(x, y, z);
      saloon.rotation.set(0, -Math.asin(ahead.z), Math.atan2(ahead.y, ahead.x), "ZYX");
      [-1, 1].forEach((s, i) => {
        lamp.set(x, y, z + 0.62).addScaledVector(ahead, 2.35).addScaledVector(right, 0.56 * s);
        beams[i].position.copy(lamp);
        beams[i].target.position.copy(lamp).addScaledVector(ahead, 10).addScaledVector(right, 0.3 * s).add(new Vector3(0, 0, -0.75));
        shafts[i].position.copy(lamp);
        shafts[i].quaternion.setFromUnitVectors(up, beams[i].target.position.clone().sub(lamp).normalize());
        setPower(shafts[i], 0.35);
      });
      tail.position.set(x, y, z + 0.42).addScaledVector(ahead, -3.1);
    },
  };
}
