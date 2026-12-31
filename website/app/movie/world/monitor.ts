// This module also ships inside the editable Northbound compositions. Keep it independent of three.js.
import { frameAt } from "../cues";
import type { PlaceName } from "./room";

export const feedSize = { width: 960, height: 540 };
export const roomExposure = 1.35;
export const feedUniforms = "uniform sampler2D uFeed; uniform vec4 uCrop; uniform float uPower;";
export const feedEmission = "totalEmissiveRadiance = min(texture2D(uFeed, uCrop.xy + vAt * uCrop.zw).rgb, vec3(30.0)) * uPower;";

const exposures: Record<PlaceName, number> = { coast: 1.3, shore: 1.3, road: 1.22, rain: 1.5, beacon: 1.85 };
// Horizontal focus of each shot when a storyboard tile crops the picture.
const middles: Record<PlaceName, number> = { coast: 0.62, shore: 0.55, road: 0.52, rain: 0.52, beacon: 0.62 };

export function monitorSettings(name: PlaceName, width: number, height: number, on = 1) {
  const ratio = width / height / (feedSize.width / feedSize.height);
  const w = Math.min(1, ratio), h = Math.min(1, 1 / ratio);
  const x = Math.min(1 - w, Math.max(0, middles[name] - w / 2));
  const crop: [number, number, number, number] = [x, (1 - h) / 2, w, h];
  return { crop, power: exposures[name] / roomExposure * on };
}

export function monitorFrame(name: PlaceName, at: number, time: number) {
  return name === "road" ? time * 0.07 % 1 : frameAt(name, at);
}
