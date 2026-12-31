import { type MeshStandardMaterial, MeshPhysicalMaterial, MeshStandardMaterial as Standard } from "three";
import { rgb, noise, noiseUniform, skyCode, type Uniforms } from "./sky";

type Rgb = readonly [number, number, number];

const bump = /* glsl */`
varying vec3 vWorld, vLocal; varying vec2 vAt;
vec3 raise(vec3 n, vec3 p, float h, float k) {
  vec3 dx = dFdx(p), dy = dFdy(p), a = cross(dy, n), b = cross(n, dx); float d = dot(dx, a);
  return normalize(abs(d) * n - k * sign(d) * (dFdx(h) * a + dFdy(h) * b));
}
`;

/**
 * Adds procedural detail to a standard material. `code` can read `P` (world position), `W`
 * (world normal), `vLocal` (position on the object), `vAt` (uv) and `far` (distance), and change diffuseColor, roughnessFactor, normal and
 * totalEmissiveRadiance. With a sky, distance fades into it.
 */
export function detailed<T extends MeshStandardMaterial>(material: T, code: string, uniforms: Uniforms = {}, sky?: Uniforms, declare = ""): T {
  material.onBeforeCompile = shader => {
    Object.assign(shader.uniforms, sky ?? { uNoise: noiseUniform() }, uniforms);
    shader.vertexShader = shader.vertexShader.replace("#include <common>", "#include <common>\nvarying vec3 vWorld, vLocal; varying vec2 vAt;").replace("#include <project_vertex>", `#include <project_vertex>
      vec4 worldly = vec4(transformed, 1.0);
      #ifdef USE_INSTANCING
        worldly = instanceMatrix * worldly;
      #endif
      vWorld = (modelMatrix * worldly).xyz; vAt = uv; vLocal = transformed;`);
    shader.fragmentShader = shader.fragmentShader.replace("#include <common>", `#include <common>\n${sky ? skyCode : noise}${bump}${declare}`)
      .replace("#include <emissivemap_fragment>", `#include <emissivemap_fragment>
        { vec3 P = vWorld, W = inverseTransformDirection(normal, viewMatrix), V = -vViewPosition; float far = length(vViewPosition);\n${code}\n}`)
      .replace("#include <opaque_fragment>", sky ? "outgoingLight = hazed(outgoingLight, vWorld - cameraPosition, length(vViewPosition));\n#include <opaque_fragment>" : "#include <opaque_fragment>");
  };
  material.customProgramCacheKey = () => declare + code + (sky ? "sky" : "");
  return material;
}

export const matte = (color: Rgb, roughness = 0.6, metalness = 0) => new Standard({ color: rgb(color), roughness, metalness });
export const lit = (color: Rgb, power: number) => new Standard({ color: 0x000000, emissive: rgb(color), emissiveIntensity: power, roughness: 0.5 });
export const lacquer = (color: Rgb, roughness = 0.3) => new MeshPhysicalMaterial({ color: rgb(color), roughness, clearcoat: 1, clearcoatRoughness: 0.06 });
