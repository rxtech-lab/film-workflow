import type { WebKey } from "@/lib/i18n/web";
import { shots, type Shot } from "./coast-reel";

/** Pixel geometry of the FlowcyCut window in /public/images. */
export const appWindow = { width: 2800, height: 1800 };
/** Where the viewer shows the film inside that window. */
export const picture = { x: 752, y: 213, width: 1286, height: 724 };

export const screens = ["timeline", "subtitles", "sound", "render"] as const;
/** Windows of their own, shown in place of the film once a diagram lines up with them. */
export const insets = ["storyboard", "three", "broadcast"] as const;
export const insetSize = { width: 2800, height: 1576 };

export interface View { x: number; y: number; width: number }
interface Rect { x: number; y: number; width: number; height: number }

/**
 * Either fill the frame with the film (`focus` works like object-position-x), or
 * fit a region of the window. Portrait screens get their own, tighter region.
 */
type Framing = { focus: number } | { wide: Rect; tall: Rect };
type Key = { at: number; frame: Framing; zoom?: number };

/** Portrait frames use the tall regions, and the tall layout of each diagram. */
export const isTall = (aspect: number) => aspect < 1;

/** A region of the film itself, in its own 1280 by 720 pixels. */
const inFilm = (x: number, y: number, width: number, height: number): Rect => {
  const scale = picture.width / 1280;
  return { x: picture.x + x * scale, y: picture.y + y * scale, width: width * scale, height: height * scale };
};

const coast: Framing = { focus: 0.68 };
const road: Framing = { focus: 0.76 };
const rain: Framing = { focus: 0.62 };
const lighthouse: Framing = { focus: 0.86 };
const diagram: Framing = { wide: inFilm(0, 0, 1280, 720), tall: inFilm(385, 0, 510, 720) };
/** All of an app window, with room to push in. */
const whole = inFilm(-32, -18, 1344, 756);
const storyboard: Framing = { wide: whole, tall: inFilm(6, 4, 510, 712) };
const three: Framing = { wide: whole, tall: inFilm(430, 0, 552, 720) };
const broadcast: Framing = { wide: whole, tall: inFilm(712, 40, 480, 666) };
const editor: Framing = {
  wide: { x: -90, y: -60, width: 2980, height: 1920 },
  tall: { x: -40, y: 0, width: 2880, height: 1800 },
};
const timeline: Framing = {
  wide: { x: -80, y: 1075, width: 2290, height: 590 },
  tall: { x: 250, y: 1055, width: 680, height: 480 },
};
const captions: Framing = {
  wide: { x: 745, y: 90, width: 2055, height: 880 },
  tall: { x: 2036, y: 90, width: 764, height: 730 },
};
const sound: Framing = {
  wide: { x: 440, y: 1175, width: 1740, height: 480 },
  tall: { x: 900, y: 1150, width: 740, height: 400 },
};
const render: Framing = {
  wide: { x: 860, y: 450, width: 1080, height: 900 },
  tall: { x: 880, y: 470, width: 1040, height: 860 },
};

/** One unbroken camera move. Positions count scroll, not seconds. */
const cameraKeys: Key[] = [
  { at: 0, frame: coast },
  { at: 0.25, frame: coast },
  { at: 1.15, frame: diagram },
  { at: 1.6, frame: diagram },
  { at: 2.25, frame: storyboard },
  { at: 3.3, frame: storyboard, zoom: 1.04 },
  { at: 3.95, frame: diagram },
  { at: 4.75, frame: diagram },
  { at: 5.3, frame: coast },
  { at: 5.4, frame: coast },
  { at: 6, frame: editor },
  { at: 6.2, frame: editor },
  { at: 6.7, frame: timeline },
  { at: 7.5, frame: timeline, zoom: 1.07 },
  { at: 8, frame: captions },
  { at: 8.8, frame: captions, zoom: 1.05 },
  { at: 9.4, frame: road },
  { at: 10.95, frame: road, zoom: 1.08 },
  { at: 11.15, frame: rain, zoom: 1.08 },
  { at: 11.9, frame: rain },
  { at: 12.5, frame: sound },
  { at: 13.3, frame: sound, zoom: 1.07 },
  { at: 14, frame: diagram },
  { at: 14.55, frame: diagram },
  { at: 15.2, frame: three },
  { at: 16.2, frame: three, zoom: 1.04 },
  { at: 16.85, frame: lighthouse },
  { at: 17, frame: lighthouse },
  { at: 17.6, frame: render },
  { at: 18.45, frame: render, zoom: 1.06 },
  { at: 19, frame: lighthouse },
  { at: 19.1, frame: lighthouse },
  { at: 19.85, frame: diagram },
  { at: 20.4, frame: diagram },
  { at: 21.05, frame: broadcast },
  { at: 22.05, frame: broadcast, zoom: 1.04 },
  { at: 22.75, frame: lighthouse },
  { at: 23.3, frame: lighthouse, zoom: 1.05 },
];

export const filmLength = cameraKeys[cameraKeys.length - 1].at;

/** The scroll range over which each shot takes over from the one before. */
export const shotCues: Record<Shot, [from: number, to: number]> = {
  coast: [-1, 0],
  plan: [0.3, 1.2], cards: [1.6, 2.25], strip: [3.4, 4.05], cut: [4.75, 5.35],
  shore: [7.6, 7.85], road: [9.05, 9.3], rain: [10.95, 11.2],
  parts: [13.35, 14.1], model: [14.55, 15.25], lighthouse: [16.25, 16.9],
  flow: [19.1, 19.9], desk: [20.4, 21.1], beacon: [22.1, 22.8],
};

/** The shot on screen, and how far its opening transition has run. */
export function shotAt(at: number) {
  const index = shots.findLastIndex(shot => at >= shotCues[shot][0]);
  const [from, to] = shotCues[shots[index]];
  return { index, progress: Math.min(1, (at - from) / (to - from)) };
}

/** The strip under the film: its pictures, and the sections between them. */
export const clips: { from: number; still?: string; label?: string }[] = [
  { from: 0, still: "coast" },
  { from: 0.75, label: "Board" },
  { from: 5.05, still: "coast" },
  { from: 7.7, still: "shore" },
  { from: 9.15, still: "road" },
  { from: 11.05, still: "rain" },
  { from: 13.7, label: "3D" },
  { from: 16.55, still: "lighthouse" },
  { from: 19.5, label: "Live" },
  { from: 22.45, still: "lighthouse" },
];

const clamp = (value: number) => Math.min(1, Math.max(0, value));
/** 0 before `from`, 1 after `to`, easing in between. */
export function ramp(at: number, from: number, to: number) {
  const x = clamp((at - from) / (to - from));
  return x * x * (3 - 2 * x);
}

function resolve({ frame, zoom = 1 }: Key, aspect: number): View {
  if ("focus" in frame) {
    const width = Math.min(picture.width, picture.height * aspect);
    return {
      x: picture.x + (picture.width - width) * frame.focus + width / 2,
      y: picture.y + picture.height / 2,
      width: width / zoom,
    };
  }
  const region = isTall(aspect) ? frame.tall : frame.wide;
  return {
    x: region.x + region.width / 2,
    y: region.y + region.height / 2,
    width: Math.max(region.width, region.height * aspect) / zoom,
  };
}

/** The centre and width of the window region on screen, for a frame of this shape. */
export function cameraAt(at: number, aspect: number): View {
  const next = cameraKeys.findIndex(key => key.at > at);
  if (next === -1) return resolve(cameraKeys[cameraKeys.length - 1], aspect);
  if (next === 0) return resolve(cameraKeys[0], aspect);
  const from = cameraKeys[next - 1], to = cameraKeys[next];
  // Holds drift at a constant speed; moves between setups ease.
  const p = from.frame === to.frame ? (at - from.at) / (to.at - from.at) : ramp(at, from.at, to.at);
  const a = resolve(from, aspect), b = resolve(to, aspect);
  const mix = (m: number, n: number) => m + (n - m) * p;
  return { x: mix(a.x, b.x), y: mix(a.y, b.y), width: mix(a.width, b.width) };
}

/** How far the widescreen matte has closed. It opens again for the last shot. */
export function matteAt(at: number) {
  return ramp(at, 0.25, 1) - ramp(at, 22.1, 22.75);
}

/** Opacity of the live film. The render sheet dims the viewer, so the film steps aside. */
export function filmOpacityAt(at: number) {
  return 1 - ramp(at, 17.05, 17.2) + ramp(at, 18.4, 18.55);
}

/** The editor is behind the film only while the film is playing in its viewer. */
export function editorOpacityAt(at: number) {
  return (at >= 5.35 ? 1 : 0) - ramp(at, 13.35, 13.75) + (at >= 16.92 ? 1 : 0) - (at >= 19.05 ? 1 : 0);
}

/** Opacity of each editor screenshot, stacked in order. */
export function screenOpacitiesAt(at: number) {
  return [
    1,
    ramp(at, 7.6, 7.75),
    // This one and the next swap in while the film fills the frame.
    at >= 10.5 ? 1 : 0,
    (at >= 16.95 ? 1 : 0) - ramp(at, 18.4, 18.6),
  ];
}

/** Each app window fades in over the diagram that matches it, and out again before the next move. */
export function insetOpacitiesAt(at: number) {
  return [[2.25, 3.35], [15.25, 16.2], [21.1, 22.05]]
    .map(([from, to]) => ramp(at, from, from + 0.2) - ramp(at, to - 0.2, to));
}

export interface Scene {
  id: string;
  still: string;
  alt: WebKey;
  title: WebKey;
  text: WebKey;
  line?: WebKey;
  /** Scroll range in which the title is on screen. */
  range: [number, number];
}

export const scenes: Scene[] = [
  {
    id: "storyboard", still: "/images/storyboard.webp", range: [0.95, 3.35],
    alt: "A storyboard with five coastal scenes, each showing its picture, action, camera, and design references",
    title: "Board the story.",
    text: "Approve your characters, places, and props, then plan each scene around them. Generate a shot or bring in your own.",
  },
  {
    id: "animatic", still: "/images/animatic.webp", range: [3.6, 4.95],
    alt: "Five storyboard scenes laid end to end on a time ruler, each as wide as it is long",
    title: "Time every shot.",
    text: "Preview the board with timed slates for anything missing. Then turn it into an editable sequence.",
  },
  {
    id: "timeline", still: "/images/timeline.webp", range: [5.85, 7.45],
    alt: "The Northbound edit with five coastal shots, subtitles, and an audio track",
    title: "Find the cut.",
    text: "Trim and reorder shots, layer effects, and preview each cut as you work.",
  },
  {
    id: "captions", still: "/images/subtitles.webp", range: [7.85, 8.9],
    alt: "The caption editor with five timed lines and a subtitle preview on the beach",
    title: "Caption every line.",
    text: "Transcribe dialogue, edit each line, and check its timing against the picture.",
  },
  {
    id: "assistant", still: "/videos/road.webp", range: [9.2, 10.05],
    alt: "A pale car on a mountain road at dusk",
    line: "Hold on the road a little longer.",
    title: "Direct the edit.",
    text: "Ask the assistant to trim a clip or move a cut. Review the changes on your timeline.",
  },
  {
    id: "music", still: "/videos/road.webp", range: [10.15, 10.95],
    alt: "Mist over the same mountain road",
    line: "Low strings, like weather coming in.",
    title: "Score the scene.",
    text: "Describe a mood, generate music with Lyria, and compare takes against the picture.",
  },
  {
    id: "voice", still: "/videos/rain.webp", range: [11.15, 12.05],
    alt: "Headlights through a rain-streaked car window",
    line: "The rain followed me all the way.",
    title: "Give it a voice.",
    text: "Write a script, choose a voice for each speaker, and regenerate individual lines as the cut changes.",
  },
  {
    id: "sound", still: "/images/sound.webp", range: [12.2, 13.35],
    alt: "An audio clip selected beneath a shot of a rainy road, with the playhead on the rain",
    title: "Mix the sound.",
    text: "Line up dialogue, music, and ambience on separate tracks. Use the waveform to time a cut.",
  },
  {
    id: "three", still: "/images/three.webp", range: [13.6, 16.35],
    alt: "A lighthouse built from simple shapes in the 3D editor, with camera and light keyframes beneath it",
    title: "Build it in 3D.",
    text: "Model a set from primitives, text, and imported meshes. Light it, keyframe the camera, and render with Blender or RealityKit.",
  },
  {
    id: "export", still: "/images/render.webp", range: [17.3, 18.55],
    alt: "The Render Sequence sheet set to 4K with H.264 video, AAC audio, and a separate caption file",
    title: "Export in 4K.",
    text: "Choose your format and resolution. Burn in subtitles or save them alongside the movie.",
  },
  {
    id: "live", still: "/images/broadcast.webp", range: [19.4, 22.15],
    alt: "Preview and Program monitors above scenes, sources, staged graphics, and the AI Director",
    title: "Take it live.",
    text: "Stream to YouTube, Twitch, or your own RTMP server while you record. The AI Director can change scenes and add overlays as you speak.",
  },
];

export const lastLine = { text: "And then I saw the beacon.", from: 22.7 } as const;
