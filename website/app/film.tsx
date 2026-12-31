"use client";

import { pageCopy } from "@/lib/i18n/web";
import type { Language } from "@/lib/i18n/routing";
import Image from "next/image";
import { Pause, Play } from "lucide-react";
import { useEffect, useMemo, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { fps, isSteady, loop, reel, scene, shots, shotStart, transitionFrames } from "./coast-reel";
import {
  appWindow, cameraAt, clips, editorOpacityAt, filmLength, filmOpacityAt, insetOpacitiesAt, insets, insetSize,
  isTall, lastLine, matteAt, picture, ramp, scenes, screenOpacitiesAt, screens, shotAt,
} from "./film-script";
import { height, width, type Look } from "./paint";
import styles from "./home.module.css";

// Keep in step with the media query in home.module.css.
const motionQuery = "(prefers-reduced-motion: no-preference) and (min-height: 480px) and (scripting: enabled)";

function subscribeToMotion(notify: () => void) {
  const query = window.matchMedia(motionQuery);
  query.addEventListener("change", notify);
  return () => query.removeEventListener("change", notify);
}

function useMotion() {
  return useSyncExternalStore(subscribeToMotion, () => window.matchMedia(motionQuery).matches, () => false);
}

/** Without the renderer, a picture stands in for each shot. */
const standIns = shots.map(shot => {
  switch (shot) {
    case "plan": case "cards": return "/images/storyboard.webp";
    case "strip": return "/images/animatic.webp";
    case "parts": case "model": return "/images/three.webp";
    case "flow": case "desk": return "/images/broadcast.webp";
    case "cut": return "/videos/coast.webp";
    case "beacon": return "/videos/lighthouse.webp";
    default: return `/videos/${shot}.webp`;
  }
});

/**
 * Plays the reel into a canvas. MotionSwift renders each frame with WebAssembly.
 * Scrolling drives the transitions, and each shot loops on its own once it is in.
 */
class Projector {
  private shot = 0;
  /** The step of its loop each shot is on, or stopped on. */
  private steps = shots.map(() => 0);
  private looping = true;
  private clock = 0;
  private drawn = -1;
  private busy = false;
  private restUntil = 0;
  private project;
  private renderer?: import("@motionswift/wasm").Renderer;

  constructor(private canvas: HTMLCanvasElement, private look: Look, private signal: AbortSignal) {
    this.project = reel(look);
    import("@motionswift/wasm")
      .then(({ loadProject }) => loadProject(this.project, { signal }))
      .then(renderer => {
        this.renderer = renderer;
        renderer.applyRevision(this.project);
      })
      .catch(this.fail);
  }

  /** The picture behind the canvas stands in for the film. */
  private fail = () => {
    if (this.signal.aborted) return;
    this.renderer = undefined;
    this.canvas.hidden = true;
  };

  private revise(scenes: typeof this.project.scenes) {
    this.project = { ...this.project, revision: this.project.revision + 1, scenes };
    this.renderer?.applyRevision(this.project);
    this.drawn = -1;
  }

  setLook(look: Look) {
    if (look.tall === this.look.tall) return;
    this.look = look;
    this.revise(shots.map((shot, i) => scene(shot, look, this.steps[i])));
  }

  /** Stops the current loop where it is, so the next transition can start from that frame. */
  private hold() {
    this.looping = false;
    if (isSteady(shots[this.shot])) return;
    this.revise(this.project.scenes.map((current, i) =>
      i === this.shot ? scene(shots[i], this.look, this.steps[i]) : current));
  }

  tick(now: number, playing: boolean, shot: number, progress: number) {
    if (this.looping && (shot !== this.shot || progress < 1)) this.hold();
    this.shot = shot;
    this.looping = progress === 1;

    const elapsed = Math.floor((now - this.clock) * fps / 1000);
    if (elapsed > 0) {
      // After a long gap, such as a hidden tab, resume instead of catching up.
      const step = elapsed > fps ? 1 : elapsed;
      this.clock = step === elapsed ? this.clock + elapsed * 1000 / fps : now;
      if (playing && this.looping && !isSteady(shots[shot])) this.steps[shot] = (this.steps[shot] + step) % loop;
    }

    const lead = transitionFrames(shots[shot]);
    const frame = shotStart(shot) + (this.looping ? lead + this.steps[shot] : Math.floor(progress * lead));
    if (!this.renderer || this.busy || now < this.restUntil || frame === this.drawn) return;
    this.busy = true;
    this.drawn = frame;
    this.renderer.renderFrame(this.canvas, frame).catch(this.fail).finally(() => {
      // Frames render on the main thread. Leave as much time free as each one
      // takes, so a slow device drops film frames before it drops scrolling.
      const done = performance.now();
      this.restUntil = done + (done - now);
      this.busy = false;
    });
  }
}

function stillSize(still: string) {
  if (still.startsWith("/videos")) return { width: 960, height: 540 };
  if (still === "/images/animatic.webp") return { width, height };
  return insets.some(name => still === `/images/${name}.webp`) ? insetSize : appWindow;
}

export default function Film({ children, lang }: { children: ReactNode; lang: Language }) {
  const { tr, translateLabel } = useMemo(() => pageCopy(lang), [lang]);
  const motion = useMotion();
  const [playing, setPlaying] = useState(true);
  const isPlaying = useRef(true);
  const track = useRef<HTMLElement>(null);
  const stage = useRef<HTMLDivElement>(null);
  const slot = useRef<HTMLDivElement>(null);
  const canvas = useRef<HTMLCanvasElement>(null);
  const scrubber = useRef<HTMLInputElement>(null);

  useEffect(() => {
    if (!motion) return;
    const section = track.current!;
    const frame = stage.current!;
    const find = (part: string) => [...frame.querySelectorAll<HTMLElement>(`[data-part="${part}"]`)];
    const [gate] = find("gate"), [world] = find("world"), [film] = find("film"), [shade] = find("shade"), [editor] = find("editor");
    const [opening] = find("opening"), [ending] = find("ending"), [playhead] = find("playhead");
    const screenshots = find("screen"), windows = find("inset"), titles = find("scene"), segments = find("clip");
    const controller = new AbortController();
    const font = getComputedStyle(frame).fontFamily;
    const look = (): Look => ({ tall: isTall(size.width / (size.height - size.top - size.bottom)), font, translate: translateLabel });

    let size = { width: 0, height: 0, top: 0, bottom: 0, travel: 1 };
    let at = -1;
    let previous = 0;
    let request = 0;

    function measure() {
      const box = slot.current!;
      size = {
        width: frame.clientWidth, height: frame.clientHeight,
        top: box.offsetTop, bottom: frame.clientHeight - box.offsetTop - box.offsetHeight,
        travel: Math.max(1, section.offsetHeight - frame.offsetHeight),
      };
    }

    measure();
    const projector = new Projector(canvas.current!, look(), controller.signal);

    function target() {
      const ratio = -section.getBoundingClientRect().top / size.travel;
      return Math.min(1, Math.max(0, ratio)) * filmLength;
    }

    function show() {
      const matte = matteAt(at);
      const top = size.top * matte, bottom = size.bottom * matte;
      const open = size.height - top - bottom;
      const view = cameraAt(at, size.width / open);
      const scale = size.width / view.width;
      gate.style.clipPath = `inset(${top}px 0 ${bottom}px)`;
      world.style.transform =
        `translate(${size.width / 2 - view.x * scale}px, ${top + open / 2 - view.y * scale}px) scale(${scale})`;
      shade.style.opacity = String(1 - matte);
      film.style.opacity = String(filmOpacityAt(at));
      editor.style.opacity = String(editorOpacityAt(at));
      screenOpacitiesAt(at).forEach((opacity, i) => { screenshots[i].style.opacity = String(opacity); });
      insetOpacitiesAt(at).forEach((opacity, i) => { windows[i].style.opacity = String(opacity); });

      const fade = 1 - ramp(at, 0.12, 0.55);
      opening.style.opacity = String(fade);
      opening.style.translate = `0 ${-60 * (1 - fade)}px`;
      opening.inert = fade === 0;
      ending.style.opacity = String(ramp(at, lastLine.from, lastLine.from + 0.25));
      scenes.forEach(({ range: [from, to] }, i) => {
        const enter = ramp(at, from, from + 0.2), leave = ramp(at, to - 0.15, to);
        titles[i].style.opacity = String(enter - leave);
        titles[i].style.setProperty("--rise", `${18 * (1 - enter) - 10 * leave}px`);
      });

      film.style.backgroundImage = `url(${standIns[shotAt(at).index]})`;
      const segment = clips.findLastIndex(clip => at >= clip.from);
      segments.forEach((element, i) => element.toggleAttribute("data-active", i === segment));
      playhead.style.left = `${100 * at / filmLength}%`;
      const input = scrubber.current!;
      input.value = String(at);
      const current = scenes.find(({ range: [from, to] }) => at >= from && at < to);
      input.setAttribute("aria-valuetext", current ? tr(current.title)
        : at < 1 ? tr("Opening") : tr("Part {n}", { n: segment + 1 }));
    }

    function tick(now: number) {
      const goal = target();
      if (at < 0) at = goal;
      const step = goal - at;
      if (step !== 0 || previous === 0) {
        // Trail the scroll slightly, so wheel steps read as one camera move.
        at = Math.abs(step) < 0.0008 ? goal : at + step * (1 - Math.exp(-(now - previous) / 95));
        show();
      }
      previous = now;
      // Nothing to draw while the render sheet or another window covers the film.
      const covered = filmOpacityAt(at) === 0 || insetOpacitiesAt(at).includes(1);
      const { index, progress } = shotAt(at);
      if (!covered) projector.tick(now, isPlaying.current, index, progress);
      request = requestAnimationFrame(tick);
    }

    const resized = new ResizeObserver(() => { measure(); projector.setLook(look()); previous = 0; });
    resized.observe(frame);
    const visible = new IntersectionObserver(([entry]) => {
      cancelAnimationFrame(request);
      previous = 0;
      if (entry.isIntersecting) request = requestAnimationFrame(tick);
    });
    visible.observe(frame);

    return () => {
      controller.abort();
      cancelAnimationFrame(request);
      resized.disconnect();
      visible.disconnect();
      opening.inert = false;
      for (const part of [opening, ...titles]) part.removeAttribute("style");
    };
  }, [motion, tr, translateLabel]);

  function togglePlaying() {
    isPlaying.current = !playing;
    setPlaying(!playing);
  }

  function scrub(to: number) {
    const section = track.current!;
    const travel = section.offsetHeight - stage.current!.offsetHeight;
    const start = section.getBoundingClientRect().top + window.scrollY;
    window.scrollTo({ top: start + to / filmLength * travel, behavior: "instant" });
  }

  return (
    <section ref={track} className={styles.track} style={{ "--length": filmLength } as React.CSSProperties}
      aria-label="FlowcyCut">
      <span id="features" className={styles.anchor} style={{ "--at": 1.35 } as React.CSSProperties} />
      <div ref={stage} className={styles.stage}>
        <div data-part="gate" className={styles.gate} aria-hidden="true">
          <div data-part="world" className={styles.world} style={appWindow}>
            <div data-part="editor" className={styles.editor}>
              {screens.map(name => (
                <div key={name} data-part="screen" style={{ backgroundImage: `url(/images/${name}.webp)` }} />
              ))}
            </div>
            <div data-part="film" className={styles.film}
              style={{ left: picture.x, top: picture.y, width: picture.width, height: picture.height }}>
              <canvas ref={canvas} width={width} height={height} />
            </div>
            {insets.map(name => (
              <div key={name} data-part="inset" className={styles.inset}
                style={{
                  left: picture.x, top: picture.y, width: picture.width, height: picture.height,
                  backgroundImage: `url(/images/${name}.webp)`,
                }} />
            ))}
          </div>
          <div data-part="shade" className={styles.shade} />
          <div className={styles.grain} />
        </div>
        <div ref={slot} className={styles.slot} />

        <div data-part="opening" className={styles.opening}>
          <h1>{tr("Your story.")}<br />{tr("Your cut.")}</h1>
          <div>
            <p>{tr("Storyboard scenes, build sets in 3D, cut, score, and go live, with an AI assistant built into your timeline.")}</p>
            {children}
          </div>
        </div>

        {scenes.map(({ id, still, alt, line, title, text }) => (
          <article key={id} data-part="scene" className={styles.scene}>
            <Image className={styles.still} src={still} alt={tr(alt)} unoptimized
              {...stillSize(still)} />
            {line && <p className={styles.line}>“{tr(line)}”</p>}
            <div className={styles.title}>
              <h2>{tr(title)}</h2>
              <p>{tr(text)}</p>
            </div>
          </article>
        ))}
        <p data-part="ending" className={styles.ending}>{tr(lastLine.text)}</p>

        <div className={styles.transport}>
          <button onClick={togglePlaying} aria-label={playing ? tr("Pause film") : tr("Play film")}>
            {playing ? <Pause size={15} fill="currentColor" /> : <Play size={15} fill="currentColor" />}
          </button>
          <div className={styles.strip}>
            {clips.map(({ from, still, label }, i) => (
              <div key={from} data-part="clip"
                style={{
                  flexGrow: (clips[i + 1]?.from ?? filmLength) - from,
                  backgroundImage: still && `url(/videos/${still}.webp)`,
                }}>{label === "Board" || label === "Live" ? tr(label) : label}</div>
            ))}
            <div data-part="playhead" className={styles.playhead} />
            <input ref={scrubber} type="range" min="0" max={filmLength} step="any" defaultValue="0"
              aria-label={tr("Scrub through the film")} onChange={event => scrub(event.currentTarget.valueAsNumber)} />
          </div>
        </div>
      </div>
    </section>
  );
}
