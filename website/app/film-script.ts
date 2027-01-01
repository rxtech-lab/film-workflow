import type { WebKey } from "@/lib/i18n/web";
import type { Language } from "@/lib/i18n/routing";
import { acts, movieLength } from "./movie/cues";
import { clamp, ramp } from "./movie/stage";

/** Portrait frames use the tall layout of each scene. */
export const isTall = (aspect: number) => aspect < 1;

export const beachLine = "Black sand beneath my feet." satisfies WebKey;

/** Split the translated sentence once, keeping punctuation with the preceding word. */
export function captionWords(line: string, lang: Language) {
  if (!Intl.Segmenter) return { words: line.split(" "), spaced: line.includes(" ") };
  const words: string[] = [];
  for (const { segment, isWordLike } of new Intl.Segmenter(lang, { granularity: "word" }).segment(line)) {
    if (isWordLike) words.push(segment);
    else if (segment.trim() && words.length) words[words.length - 1] += segment;
  }
  return { words, spaced: line.includes(" ") };
}

/** The strip under the film: its shots, and the sections between them. */
export const clips: { from: number; still: string; label?: WebKey | "3D" }[] = [
  { from: 0, still: "coast" },
  { from: 0.75, still: "coast", label: "Board" },
  { from: 5.05, still: "coast" },
  { from: 7.7, still: "shore" },
  { from: 9.2, still: "road" },
  { from: 11.08, still: "rain" },
  { from: 13.5, still: "lighthouse", label: "3D" },
  { from: 16.6, still: "lighthouse" },
  { from: 19.4, still: "lighthouse", label: "Live" },
  { from: 22.45, still: "lighthouse" },
];

/** How far the picture has moved up to make room for the scene titles. It moves back for the last shot. */
export function matteAt(at: number) {
  return ramp(at, 0.25, 1) - ramp(at, acts.finale, 22.75);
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
    line: beachLine,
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

/** The screenshots' own sizes, in pixels. */
export function stillSize(still: string) {
  if (still.startsWith("/videos") || still === "/images/animatic.webp") return { width: 1600, height: 900 };
  return { width: 2800, height: ["storyboard", "three", "broadcast"].some(name => still.includes(name)) ? 1576 : 1800 };
}

export const lastLine = { text: "And then I saw the beacon.", from: 22.7 } as const;
export const filmLength = movieLength;

/**
 * How far the lamp in the closing picture has turned to face the viewer, for a section `top` pixels
 * down the window. It starts once the picture fills the window, and swings onto the viewer just as
 * the halves part and the title shows between them. Keep in step with the `.cut` ranges in home.module.css.
 */
export function facingAt(top: number, height: number, viewport: number) {
  const x = clamp(-top / (0.5 * (height - viewport)));
  return x * x * (2 - x);
}
/** Whether the halves of the closing picture have slid off screen. */
export const hasParted = (top: number, height: number, viewport: number) => -top > 0.75 * (height - viewport);
