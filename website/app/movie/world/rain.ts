import { Mesh, PlaneGeometry, Scene, ShaderMaterial } from "three";
import type { Place } from "./engine";
import { noise, noiseUniform } from "./sky";

/**
 * Through the windscreen at night. The glass is in focus and the road beyond it is not, so
 * the road is soft discs of light, and each drop holds a small upside-down picture of it.
 */
export function rain(): Place {
  const uniforms = { uNoise: noiseUniform(), uTime: { value: 0 }, uDash: { value: -0.19 }, uDrive: { value: 0 } };
  const pane = new Mesh(new PlaneGeometry(2, 2), new ShaderMaterial({
    uniforms, depthTest: false, depthWrite: false,
    vertexShader: "varying vec2 vP; void main() { vec4 far = inverse(projectionMatrix) * vec4(position.xy, 1.0, 1.0); vP = far.xy / -far.z; gl_Position = vec4(position.xy, 0.0, 1.0); }",
    fragmentShader: /* glsl */`${noise} uniform float uTime, uDash, uDrive; varying vec2 vP;
      vec4 dice(vec2 id) { return textureLod(uNoise, (mod(id, 256.0) + 0.5) / 256.0, 0.0); }
      /** A light at \`at\` metres (right, ahead, up from the eye), and its streak on the wet road. */
      vec3 bulb(vec2 p, vec3 at, float size, vec3 color, float blur) {
        vec2 q = at.xz / at.y; float r = blur + size / at.y, d = length((p - q) * vec2(1.0, 1.04)), soft = 0.0016 + r * 0.12, disc = 1.0 - smoothstep(r - soft, r + soft, d);
        disc *= 0.72 + 0.5 * smoothstep(r * 0.6, r, d); vec3 sum = color * (disc * min(1.0, 0.00055 / (r * r)) + 0.0045 * exp(-d * d / 0.010));
        float low = (-1.25 - (at.z + 1.25)) / at.y, below = q.y - p.y, wide = r * 0.75 + 0.008; vec2 s = p - vec2(q.x, low); float shimmer = 0.45 + 1.1 * lay(vec2(p.x * 20.0, p.y * 190.0 + uTime * 0.6));
        return sum + color * 0.075 * shimmer * exp(-s.x * s.x / (wide * wide)) * exp(-s.y * s.y / 0.012) * smoothstep(0.0, 0.02, -p.y);
      }
      vec3 outside(vec2 p, float blur) {
        vec3 c = mix(vec3(0.030, 0.042, 0.062), vec3(0.006, 0.011, 0.021), smoothstep(0.0, 0.30, abs(p.y))); c = mix(c, vec3(0.006, 0.008, 0.011), smoothstep(0.0, 0.05, abs(p.x) * 0.10 - abs(p.y) * 0.55) * 0.8);
        c += vec3(0.020, 0.017, 0.013) * exp(-p.y * p.y / 0.003);
        for (int k = 0; k < 3; k++) { float y = 96.0 - mod(uDrive * 1.5 + uTime * 9.5 + 30.0 + float(k) * 31.0, 93.0), on = 1.0 - smoothstep(74.0, 94.0, y); if (on <= 0.0) continue; vec3 glow = vec3(1.0, 0.86, 0.62) * 4.6 * on; c += bulb(p, vec3(-4.32, y, -0.53), 0.10, glow, blur) + bulb(p, vec3(-3.08, y, -0.53), 0.10, glow, blur); }
        float lead = 26.0 + 3.0 * sin(uTime * 0.23), brake = 2.6 + 4.0 * smoothstep(0.82, 0.9, sin(uTime * 0.41 + 1.0)); c += bulb(p, vec3(-0.45, lead, -0.4), 0.08, vec3(1.0, 0.05, 0.025) * brake, blur) + bulb(p, vec3(0.80, lead, -0.4), 0.08, vec3(1.0, 0.05, 0.025) * brake, blur);
        for (int k = 0; k < 6; k++) { float y = 164.0 - mod(uDrive + uTime * 7.0 + float(k) * 26.0, 156.0); c += bulb(p, vec3(6.2, y, 5.2), 0.13, vec3(1.0, 0.42, 0.10) * 2.3 * (1.0 - smoothstep(130.0, 160.0, y)), blur); }
        for (int k = 0; k < 14; k++) { vec4 r = dice(vec2(float(k), 77.0)); c += bulb(p, vec3((r.x - 0.5) * 240.0, 230.0 + 60.0 * r.w, 3.0 + 20.0 * r.y), 0.15, (r.z > 0.45 ? vec3(1.0, 0.50, 0.16) : vec3(0.45, 0.70, 1.0)) * (0.25 + 0.75 * r.w), blur * 0.8); }
        return c;
      }
      /** Beads resting on the glass. Returns the way across one, and how much of it is there. */
      vec3 beads(vec2 p, float cell, float fill, float salt) {
        vec2 id = floor(p / cell), best = vec2(0.0); float there = 0.0;
        vec4 r = dice(id + salt), s = dice(id + salt + 57.0); float size = cell * (0.16 + 0.27 * r.z * r.z) * step(r.w, fill); if (size <= 0.0) return vec3(0.0);
        vec2 middle = (id + 0.5 + (r.xy - 0.5) * 0.42) * cell, d = p - middle; d.y *= 0.86 + 0.14 * sign(d.y); d *= 1.0 + 0.22 * (vec2(lay(d / size * 0.8 + s.xy * 40.0), lay(d / size * 0.8 + s.zw * 40.0)) - 0.5) * 2.0; d /= size; float l = length(d);
        // Each one swells for a while, then is swept away and starts again.
        float life = fract(uTime * (0.02 + 0.03 * s.x) + s.y), grown = smoothstep(0.0, 0.25, life) * (1.0 - smoothstep(0.96, 1.0, life)); l /= max(grown, 0.02);
        return vec3(d / max(grown, 0.02), 1.0 - smoothstep(0.90, 1.0, l));
      }
      /** Drops that run down, and the wet track each one leaves. */
      vec4 runner(vec2 p, float wide, float salt) {
        float column = floor(p.x / wide); vec4 r = dice(vec2(column, salt)); float speed = 0.05 + 0.10 * r.x, tall = 1.5, go = uTime * speed + r.y * tall; go += 0.030 * sin(go * 40.0) + 0.012 * sin(go * 97.0 + r.z * 6.0);
        float head = 0.75 - mod(go, tall), x = (column + 0.5 + (r.z - 0.5) * 0.4) * wide + 0.0045 * sin(p.y * 34.0 + r.w * 40.0) + 0.002 * sin(p.y * 90.0 + r.x * 9.0), size = 0.0066 + 0.0052 * r.w;
        vec2 d = (p - vec2(x, head)) / size; d.y *= d.y > 0.0 ? 0.55 : 1.0; float drop = 1.0 - smoothstep(0.90, 1.0, length(d)), above = p.y - head, track = smoothstep(0.0, 0.01, above) * (1.0 - smoothstep(0.12, 0.42, above)) * (1.0 - smoothstep(size * 0.55, size * 0.95, abs(p.x - x)));
        float step_ = 0.011, spot = floor(p.y / step_); vec4 q = dice(vec2(spot, column + salt)); vec2 b = (p - vec2(x + (q.x - 0.5) * 0.003, (spot + 0.5) * step_)) / (0.0012 + 0.0022 * q.y); float left = (1.0 - smoothstep(0.88, 1.0, length(b))) * step(0.012, above) * step(above, 0.5) * step(q.z, 0.72);
        return left > drop ? vec4(b, left, track) : vec4(d, drop, track);
      }
      void main() {
        vec2 p = vP; vec4 a = runner(p, 0.044, 3.0), b = runner(p + 0.017, 0.071, 19.0); if (b.z > a.z) a.xyz = b.xyz; float track = max(a.w, b.w);
        vec3 drop = a.xyz, bead = beads(p, 0.030, 0.55, 5.0) * vec3(1.0, 1.0, 1.0 - track); if (bead.z > drop.z) drop = bead;
        bead = beads(p + 0.011, 0.0135, 0.62, 91.0) * vec3(1.0, 1.0, 1.0 - track); if (bead.z > drop.z) drop = bead; bead = beads(p + 0.004, 0.0062, 0.5, 143.0) * vec3(1.0, 1.0, 1.0 - track); if (bead.z > drop.z) drop = bead;
        vec2 bent = p + vec2(0.0, 0.004) * track; vec3 far = outside(bent, 0.024);
        // Mist on the glass spreads the light a little, except where a drop has run.
        far += (0.020 + 0.05 * fbm(p * 14.0, 5)) * vec3(0.10, 0.14, 0.19) * (1.0 - track);
        if (drop.z > 0.001) {
          float l = min(length(drop.xy), 1.0), lens = 0.20 + 0.42 * l * l; vec3 inside = outside(-drop.xy * lens + vec2(0.0, 0.02), 0.012) * 1.25 * (1.0 - 0.88 * smoothstep(0.62, 1.0, l));
          inside += vec3(0.35, 0.42, 0.5) * 0.22 * exp(-dot(drop.xy - vec2(-0.3, 0.5), drop.xy - vec2(-0.3, 0.5)) * 30.0) + vec3(0.05, 0.065, 0.085) * smoothstep(0.2, 0.9, -drop.y) * (1.0 - smoothstep(0.75, 1.0, l)); far = mix(far, inside, drop.z);
        }
        // The dashboard, lit by its dials.
        float rim = uDash + 0.018 * (1.0 - p.x * p.x * 3.0), d = rim - p.y, dash = smoothstep(-0.003, 0.004, d); vec3 cloth = vec3(0.0035, 0.0035, 0.004) * (0.6 + 0.8 * lay(p * 420.0)) + vec3(0.05, 0.022, 0.006) * exp(-pow((p.x + 0.16) / 0.13, 2.0)) * exp(-max(d, 0.0) * 26.0) + vec3(0.020, 0.026, 0.034) * exp(-abs(d) / 0.004);
        gl_FragColor = vec4(mix(far, cloth, dash), 1.0);
      }`,
  }));
  pane.frustumCulled = false;
  const scene = new Scene();
  scene.add(pane);
  return { scene, exposure: 1.5, bloom: 0.17, ambient: 0, studio: new Scene(), update(t, camera, f) { uniforms.uTime.value = t; uniforms.uDrive.value = 70 * f; uniforms.uDash.value = camera.aspect < 1 ? -0.40 : -0.185; } };
}
