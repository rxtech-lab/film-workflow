import {
  Color, GLSL3, HalfFloatType, LinearFilter, Matrix4, Mesh, NoToneMapping, OrthographicCamera, PCFShadowMap, PerspectiveCamera, Plane, PlaneGeometry, PMREMGenerator, RawShaderMaterial, Scene, Texture, Vector2, Vector3,
  Vector4, WebGLRenderer, WebGLRenderTarget, type IUniform, type Object3D,
} from "three";
import { dome, type Uniforms } from "./sky";

/** One location or room. */
export interface Place {
  scene: Scene;
  exposure: number;
  /** How much bright light spreads. */
  bloom: number;
  /** The strength of light from the sky, or from `studio` where there is none. */
  ambient: number;
  sky?: Uniforms;
  studio?: Scene;
  /** Shadows never change, so one pass of them is enough. */
  still?: boolean;
  /** A level surface that reflects the scene. */
  mirror?: Mirror;
  /** How far the lamp has turned to face the camera, from 0 to 1. Without it, the lamp sweeps by the clock. */
  facing?: number;
  /** `t` is a clock in seconds, and `f` how far the scroll has moved the shot on. */
  update(t: number, camera: PerspectiveCamera, f: number): void;
}

const flat = new PlaneGeometry(2, 2), eye = new OrthographicCamera(-1, 1, 1, -1, 0, 1);
class Pass {
  readonly uniforms: Record<string, IUniform>;
  private scene = new Scene();
  constructor(code: string, uniforms: Record<string, unknown>) {
    this.uniforms = Object.fromEntries(Object.entries(uniforms).map(([name, value]) => [name, { value }]));
    this.scene.add(new Mesh(flat, new RawShaderMaterial({
      uniforms: this.uniforms, glslVersion: GLSL3, depthTest: false, depthWrite: false,
      vertexShader: "in vec3 position; out vec2 vUv; void main() { vUv = position.xy * 0.5 + 0.5; gl_Position = vec4(position.xy, 0.0, 1.0); }",
      fragmentShader: `precision highp float; in vec2 vUv; out vec4 pc_fragColor;\n${code}`,
    })));
  }
  run(renderer: WebGLRenderer, target: WebGLRenderTarget | null) { renderer.setRenderTarget(target); renderer.render(this.scene, eye); }
}
export const target = (width: number, height: number, samples = 0, depth = false) =>
  new WebGLRenderTarget(width, height, { type: HalfFloatType, samples, depthBuffer: depth, minFilter: LinearFilter, magFilter: LinearFilter, generateMipmaps: false });

/** Draws the scene from below a level plane, for wet sand, wet roads and polished tables. */
export class Mirror {
  readonly uniforms = { uMirror: { value: null as Texture | null }, uMirrorAt: { value: new Matrix4() } };
  private camera = new PerspectiveCamera();
  private image = target(16, 16, 0, true);
  constructor(private level: number, private hidden: () => Object3D[]) { this.uniforms.uMirror.value = this.image.texture; }

  draw(renderer: WebGLRenderer, scene: Scene, camera: PerspectiveCamera, width: number, height: number) {
    const w = Math.max(16, Math.round(width / 2)), h = Math.max(16, Math.round(height / 2)), from = this.camera;
    if (this.image.width !== w || this.image.height !== h) this.image.setSize(w, h);
    const look = new Vector3(0, 0, -1).transformDirection(camera.matrixWorld), up = new Vector3(0, 1, 0).transformDirection(camera.matrixWorld);
    from.position.set(camera.position.x, camera.position.y, 2 * this.level - camera.position.z);
    from.up.set(up.x, up.y, -up.z);
    from.lookAt(from.position.x + look.x, from.position.y + look.y, from.position.z - look.z);
    from.updateMatrixWorld();
    from.projectionMatrix.copy(camera.projectionMatrix);
    from.projectionMatrixInverse.copy(camera.projectionMatrixInverse);
    this.uniforms.uMirrorAt.value.set(0.5, 0, 0, 0.5, 0, 0.5, 0, 0.5, 0, 0, 0.5, 0.5, 0, 0, 0, 1).multiply(from.projectionMatrix).multiply(from.matrixWorldInverse);
    // Bring the near plane up to the surface, so nothing below it shows.
    const plane = new Plane(new Vector3(0, 0, 1), -this.level - 0.01).applyMatrix4(from.matrixWorldInverse), p = from.projectionMatrix.elements, cut = new Vector4(plane.normal.x, plane.normal.y, plane.normal.z, plane.constant);
    const q = new Vector4((Math.sign(cut.x) + p[8]) / p[0], (Math.sign(cut.y) + p[9]) / p[5], -1, (1 + p[10]) / p[14]);
    cut.multiplyScalar(2 / cut.dot(q));
    [p[2], p[6], p[10], p[14]] = [cut.x, cut.y, cut.z + 1, cut.w];
    const away = this.hidden().filter(object => object.visible);
    away.forEach(object => { object.visible = false; });
    renderer.setRenderTarget(this.image);
    renderer.clear();
    renderer.render(scene, from);
    away.forEach(object => { object.visible = true; });
  }
}
/** Reads a mirror, softened by `blur`, at a world position nudged by `shift`. */
export const mirrorCode = /* glsl */`
uniform sampler2D uMirror; uniform mat4 uMirrorAt;
vec3 mirrored(vec3 p, vec2 shift, float blur) {
  vec4 q = uMirrorAt * vec4(p, 1.0); vec2 at = q.xy / q.w + shift; vec3 sum = vec3(0.0); float a = 6.28 * fract(sin(dot(gl_FragCoord.xy, vec2(12.9898, 78.233))) * 43758.5), total = 0.0;
  for (int i = 0; i < 9; i++) { float r = sqrt((float(i) + 0.5) / 9.0), b = a + float(i) * 2.399; vec3 c = min(texture2D(uMirror, at + vec2(cos(b) * 0.55, sin(b) * 1.5) * r * blur).rgb, vec3(14.0)); sum += c; total += 1.0; }
  return sum / total;
}
`;

export interface Cut { place: Place; camera: PerspectiveCamera; f: number }

/** Renders places to the canvas: light in full range, a soft glow, then a film-like finish. */
export class Engine {
  readonly renderer: WebGLRenderer;
  private pictures: [WebGLRenderTarget, WebGLRenderTarget];
  private joined = target(16, 16);
  private glows = Array.from({ length: 5 }, () => target(8, 8));
  private join = new Pass("uniform sampler2D a, b; uniform float ea, eb, mixed, wiped; uniform vec4 region; void main() { vec3 x = texture(a, vUv).rgb * ea, y = texture(b, vUv).rgb * eb; float m = wiped > 0.5 ? step(vUv.x, region.x + region.z * mixed) : mixed; pc_fragColor = vec4(min(mix(x, y, mixed > 0.0 ? m : 0.0), vec3(60.0)), 1.0); }",
    { a: null, b: null, ea: 1, eb: 1, mixed: 0, wiped: 0, region: new Vector4(0, 0, 1, 1) });
  private down = new Pass("uniform sampler2D a; uniform vec2 px; void main() { vec3 c = texture(a, vUv).rgb * 4.0; for (int i = 0; i < 4; i++) { vec2 o = vec2(i % 2 * 2 - 1, i / 2 * 2 - 1); c += texture(a, vUv + o * px).rgb * 2.0 + texture(a, vUv + o * px * 2.0 * vec2(i % 2, 1 - i % 2)).rgb; } pc_fragColor = vec4(c / 16.0, 1.0); }", { a: null, px: new Vector2() });
  private up = new Pass("uniform sampler2D a, b; uniform vec2 px; void main() { vec3 c = vec3(0.0); for (int x = -1; x < 2; x++) for (int y = -1; y < 2; y++) c += texture(b, vUv + vec2(x, y) * px).rgb * float((2 - abs(x)) * (2 - abs(y))); pc_fragColor = vec4(mix(texture(a, vUv).rgb, c / 16.0, 0.62), 1.0); }", { a: null, b: null, px: new Vector2() });
  private finish = new Pass(/* glsl */`
    #define saturate(a) clamp(a, 0.0, 1.0)
    #include <tonemapping_pars_fragment>
    #include <colorspace_pars_fragment>
    uniform sampler2D a, b; uniform float bloom, time; uniform vec4 region;
    void main() {
      vec3 c = mix(texture(a, vUv).rgb, texture(b, vUv).rgb, bloom); vec2 q = (vUv - region.xy) / region.zw - 0.5; c *= 1.0 - 0.55 * smoothstep(0.30, 0.95, length(q * vec2(1.0, 0.8)));
      c = AgXToneMapping(c); c = pow(c, vec3(1.16)) * 1.06; float grey = dot(c, vec3(0.2126, 0.7152, 0.0722)); c = max(mix(vec3(grey), c, 1.18), 0.0);
      float grain = fract(sin(dot(gl_FragCoord.xy + time * 61.0, vec2(12.9898, 78.233))) * 43758.5453) - 0.5;
      pc_fragColor = vec4(sRGBTransferOETF(vec4(c, 1.0)).rgb + grain * 0.012, 1.0);
    }`, { a: null, b: null, bloom: 0.1, time: 0, region: new Vector4(0, 0, 1, 1), toneMappingExposure: 1 });

  constructor(canvas: HTMLCanvasElement) {
    const renderer = this.renderer = new WebGLRenderer({ canvas, antialias: false, alpha: false, depth: false, stencil: false, powerPreference: "high-performance" });
    renderer.toneMapping = NoToneMapping;
    renderer.shadowMap.enabled = true;
    renderer.shadowMap.type = PCFShadowMap;
    renderer.shadowMap.autoUpdate = false;
    renderer.setPixelRatio(1);
    renderer.setClearColor(new Color(0, 0, 0), 1);
    renderer.info.autoReset = true;
    const samples = Math.min(4, renderer.capabilities.maxSamples);
    this.pictures = [target(16, 16, samples, true), target(16, 16, samples, true)];
  }

  setSize(width: number, height: number) {
    if (this.joined.width === width && this.joined.height === height) return;
    this.renderer.setSize(width, height, false);
    for (const image of [...this.pictures, this.joined]) image.setSize(width, height);
    this.glows.forEach((image, i) => image.setSize(Math.max(2, width >> i + 1), Math.max(2, height >> i + 1)));
  }

  /** Gets a place's shaders ready off to the side, so its first frame does not stall. */
  async warm(cut: Cut) {
    this.prepare(cut.place);
    cut.place.update(0, cut.camera, cut.f);
    this.renderer.setRenderTarget(this.pictures[0]);
    const ready = this.renderer.compileAsync(cut.place.scene, cut.camera);
    this.renderer.setRenderTarget(null);
    await ready;
  }

  /** Works out the light a place receives from its sky or its lamps, once. */
  prepare(place: Place) {
    if (place.scene.environment) return;
    const maker = new PMREMGenerator(this.renderer), around = place.studio ?? new Scene();
    if (!place.studio && place.sky) around.add(dome(place.sky));
    place.scene.environment = maker.fromScene(around, 0, 0.1, 5000).texture;
    place.scene.environmentIntensity = place.ambient;
    maker.dispose();
    this.renderer.shadowMap.needsUpdate = true;
  }

  /** Draws a place into a picture of its own, such as a screen in the room. */
  picture({ place, camera, f }: Cut, t: number, into: WebGLRenderTarget) {
    this.prepare(place);
    place.update(t, camera, f);
    place.scene.updateMatrixWorld();
    if (!place.still) this.renderer.shadowMap.needsUpdate = true;
    place.mirror?.draw(this.renderer, place.scene, camera, into.width, into.height);
    this.renderer.setRenderTarget(into);
    this.renderer.clear();
    this.renderer.render(place.scene, camera);
  }

  /** Draws the frame: one place, or a dissolve or wipe between two. `region` is in fractions of the canvas, from the bottom left. */
  frame(first: Cut, second: Cut | undefined, mixed: number, wiped: boolean, t: number, region: Vector4) {
    const { renderer, join, down, up, finish, glows } = this;
    this.picture(first, t, this.pictures[0]);
    if (second) this.picture(second, t, this.pictures[1]);
    const over = second ?? first;
    Object.entries({ a: this.pictures[0].texture, b: this.pictures[second ? 1 : 0].texture, ea: first.place.exposure, eb: over.place.exposure, mixed, wiped: wiped ? 1 : 0, region }).forEach(([name, value]) => { join.uniforms[name].value = value; });
    join.run(renderer, this.joined);
    let from = this.joined;
    for (const image of glows) {
      down.uniforms.a.value = from.texture;
      down.uniforms.px.value.set(1 / from.width, 1 / from.height);
      down.run(renderer, image);
      from = image;
    }
    const spread = [...glows];
    let wide = spread.pop()!;
    while (spread.length) {
      const sharp = spread.pop()!, out = this.steps[spread.length] ??= target(8, 8);
      if (out.width !== sharp.width || out.height !== sharp.height) out.setSize(sharp.width, sharp.height);
      up.uniforms.a.value = sharp.texture;
      up.uniforms.b.value = wide.texture;
      up.uniforms.px.value.set(1 / wide.width, 1 / wide.height);
      up.run(renderer, out);
      wide = out;
    }
    finish.uniforms.a.value = this.joined.texture;
    finish.uniforms.b.value = wide.texture;
    finish.uniforms.bloom.value = first.place.bloom + (over.place.bloom - first.place.bloom) * mixed;
    finish.uniforms.time.value = t % 10;
    finish.uniforms.region.value = region;
    finish.run(renderer, null);
  }
  private steps: WebGLRenderTarget[] = [];

  dispose() {
    [...this.pictures, this.joined, ...this.glows, ...this.steps].forEach(image => image.dispose());
    this.renderer.dispose();
  }
}
