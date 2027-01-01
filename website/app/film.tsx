"use client";

import { pageCopy } from "@/lib/i18n/web";
import type { Language } from "@/lib/i18n/routing";
import Image from "next/image";
import { AudioLines, ChevronDown, Download, Pause, Play, Volume2 } from "lucide-react";
import { useEffect, useMemo, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import { FilmMusic } from "./film-music";
import { beachLine, captionWords, clips, filmLength, isTall, lastLine, matteAt, scenes, stillSize } from "./film-script";
import { clamp, ramp } from "./movie/stage";
import { Projector, type View } from "./projector";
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

/** How fast Play moves through the film, in scroll units a second. The whole film takes about 78 seconds. */
const playRate = 0.3;

const travel = (section: HTMLElement, frame: HTMLElement) => Math.max(1, section.offsetHeight - frame.offsetHeight);

/** How far the page has scrolled through the film, from 0 to 1. */
function position(section: HTMLElement, frame: HTMLElement) {
  return clamp(-section.getBoundingClientRect().top / travel(section, frame));
}

/** Scrolls the page to a point in the film. */
function seek(section: HTMLElement, frame: HTMLElement, to: number) {
  const start = section.getBoundingClientRect().top + window.scrollY;
  window.scrollTo({ top: start + to / filmLength * travel(section, frame), behavior: "instant" });
}

/** The point in the film the music plays for. Without motion, it is the scene being read. */
function musicAt(section: HTMLElement, frame: HTMLElement, motion: boolean) {
  if (motion) return position(section, frame) * filmLength;
  const reading = [...frame.querySelectorAll('[data-part="scene"]')].findLastIndex(scene => scene.getBoundingClientRect().top < window.innerHeight / 2);
  return scenes[reading]?.range[0] ?? 0;
}

export default function Film({ children, lang }: { children: ReactNode; lang: Language }) {
  const { tr, translateLabel } = useMemo(() => pageCopy(lang), [lang]);
  const motion = useMotion();
  // Playing scrolls the page through the film. Only Pause also stops the water and the lights.
  const [playing, setPlaying] = useState(false);
  const [frozen, setFrozen] = useState(false);
  const isFrozen = useRef(false);
  const [withSound, setWithSound] = useState(false);
  const [audioError, setAudioError] = useState(false);
  const music = useRef<FilmMusic | null>(null);
  const track = useRef<HTMLElement>(null);
  const stage = useRef<HTMLDivElement>(null);
  const slot = useRef<HTMLDivElement>(null);
  const screen = useRef<HTMLDivElement>(null);
  const scrubber = useRef<HTMLInputElement>(null);

  useEffect(() => () => {
    music.current?.close();
    music.current = null;
  }, []);

  useEffect(() => {
    if (!withSound || frozen) return;
    function follow() {
      music.current?.follow(stage.current!.getBoundingClientRect(), window.innerHeight, musicAt(track.current!, stage.current!, motion));
    }
    function hide() {
      if (document.hidden) {
        music.current?.pause();
        setWithSound(false);
      }
    }
    window.addEventListener("scroll", follow, { passive: true });
    window.addEventListener("resize", follow);
    document.addEventListener("visibilitychange", hide);
    return () => {
      window.removeEventListener("scroll", follow);
      window.removeEventListener("resize", follow);
      document.removeEventListener("visibilitychange", hide);
    };
  }, [withSound, frozen, motion]);

  useEffect(() => {
    if (!playing || !motion) return;
    const controller = new AbortController(), { signal } = controller;
    const stop = () => setPlaying(false);
    let at = position(track.current!, stage.current!) * filmLength;
    if (at > filmLength - 0.01) at = 0;
    let previous = 0, left = window.scrollY, request = 0;
    function step(now: number) {
      // The scrollbar, a key or a link has moved the page. Leave it there.
      if (Math.abs(window.scrollY - left) > 2) return stop();
      if (previous) at = Math.min(filmLength, at + Math.min(100, now - previous) / 1000 * playRate);
      previous = now;
      seek(track.current!, stage.current!, at);
      left = window.scrollY;
      if (at === filmLength) return stop();
      request = requestAnimationFrame(step);
    }
    request = requestAnimationFrame(step);
    window.addEventListener("wheel", stop, { passive: true, signal });
    window.addEventListener("touchmove", stop, { passive: true, signal });
    return () => {
      controller.abort();
      cancelAnimationFrame(request);
    };
  }, [playing, motion]);

  useEffect(() => {
    if (!audioError) return;
    const timeout = window.setTimeout(() => setAudioError(false), 4500);
    return () => window.clearTimeout(timeout);
  }, [audioError]);

  useEffect(() => {
    if (!motion) return;
    const section = track.current!;
    const frame = stage.current!;
    const find = (part: string) => [...frame.querySelectorAll<HTMLElement>(`[data-part="${part}"]`)];
    const [gate] = find("gate"), [shade] = find("shade"), [opening] = find("opening"), [ending] = find("ending"), [more] = find("more"), [playhead] = find("playhead");
    const titles = find("scene"), segments = find("clip");
    // A hot reload can leave an earlier run's styles behind.
    gate.removeAttribute("style");
    const controller = new AbortController();
    const projector = new Projector(screen.current!, {
      font: getComputedStyle(frame).fontFamily, translate: translateLabel, caption: captionWords(tr(beachLine), lang),
    }, controller.signal);

    let size = { width: 0, height: 0, top: 0, bottom: 0 };
    let at = -1;
    let clock = 0;
    let drawn = "";
    let previous = 0;
    let request = 0;

    function measure() {
      const box = slot.current!;
      size = {
        width: frame.clientWidth, height: frame.clientHeight,
        top: box.offsetTop, bottom: frame.clientHeight - box.offsetTop - box.offsetHeight,
      };
    }
    measure();

    function view(): View {
      const matte = matteAt(at), top = size.top * matte, bottom = size.bottom * matte;
      return {
        width: size.width, height: size.height, tall: isTall(size.width / (size.height - size.top - size.bottom)),
        region: { x: 0, y: top, width: size.width, height: size.height - top - bottom },
      };
    }

    function show() {
      shade.style.opacity = String(1 - matteAt(at));

      const fade = 1 - ramp(at, 0.12, 0.55);
      opening.style.opacity = String(fade);
      opening.style.translate = `0 ${-60 * (1 - fade)}px`;
      opening.inert = fade === 0;
      ending.style.opacity = String(ramp(at, lastLine.from, lastLine.from + 0.25));
      const over = ramp(at, lastLine.from + 0.25, filmLength - 0.05);
      more.style.opacity = String(over);
      more.inert = over === 0;
      scenes.forEach(({ range: [from, to] }, i) => {
        const enter = ramp(at, from, from + 0.2), leave = ramp(at, to - 0.15, to);
        titles[i].style.opacity = String(enter - leave);
        titles[i].style.setProperty("--rise", `${18 * (1 - enter) - 10 * leave}px`);
      });

      const segment = clips.findLastIndex(clip => at >= clip.from);
      segments.forEach((element, i) => element.toggleAttribute("data-active", i === segment));
      // Until the scenes are ready, or where they cannot run, a still stands in for them.
      if (!projector.showing) gate.style.backgroundImage = `url(/videos/${clips[segment].still}.webp)`;
      playhead.style.left = `${100 * at / filmLength}%`;
      const input = scrubber.current!;
      input.value = String(at);
      const current = scenes.find(({ range: [from, to] }) => at >= from && at < to);
      input.setAttribute("aria-valuetext", current ? tr(current.title)
        : at < 1 ? tr("Opening") : tr("Part {n}", { n: segment + 1 }));
    }

    function tick(now: number) {
      const goal = position(section, frame) * filmLength;
      if (at < 0) at = goal;
      const step = goal - at;
      if (step !== 0 || previous === 0) {
        // Trail the scroll slightly, so wheel steps read as one camera move.
        at = Math.abs(step) < 0.0008 ? goal : at + step * (1 - Math.exp(-(now - previous) / 95));
        show();
      }
      // After a long gap, such as a hidden tab, resume instead of catching up.
      if (!isFrozen.current && previous) clock += Math.min(100, now - previous) / 1000;
      projector.pace(now - previous);
      previous = now;
      // Camera moves get every frame. Between them, the water and the lights keep running at 30 a second.
      const next = `${at}:${step === 0 ? Math.floor(clock * 30) : clock}:${size.width}x${size.height}:${projector.stamp}`;
      if (next !== drawn && projector.draw(at, clock, view(), now)) drawn = next;
      request = requestAnimationFrame(tick);
    }

    const resized = new ResizeObserver(() => { measure(); previous = 0; });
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
      for (const part of [gate, opening, more, ...titles]) part.removeAttribute("style");
    };
  }, [motion, lang, tr, translateLabel]);

  function playSound() {
    function failed() {
      music.current?.close();
      music.current = null;
      setWithSound(false);
      setAudioError(true);
    }
    try {
      music.current ??= new FilmMusic(failed);
      music.current.follow(stage.current!.getBoundingClientRect(), window.innerHeight, musicAt(track.current!, stage.current!, motion));
      setAudioError(false);
      setWithSound(true);
    } catch {
      failed();
    }
  }

  function toggleSound() {
    if (withSound) {
      music.current?.pause();
      setWithSound(false);
      return;
    }
    freeze(false);
    playSound();
  }

  function freeze(still: boolean) {
    isFrozen.current = still;
    setFrozen(still);
  }

  function togglePlaying() {
    setPlaying(!playing);
    freeze(playing);
    if (withSound) {
      if (playing) music.current?.pause();
      else playSound();
    }
  }

  const soundButton = (
    <button type="button" className={styles.sound} onClick={toggleSound} aria-pressed={withSound}
      aria-label={tr("Background music")} title={withSound ? tr("Pause background music") : tr("Play background music")}>
      {withSound ? <Volume2 size={17} aria-hidden /> : <AudioLines size={17} aria-hidden />}
      <span>{tr("Background music")}</span>
    </button>
  );

  const projectDownload = (
    <a className={styles.projectDownload} href="/api/v1/film/northbound" download
      aria-label={tr("Download project")} title={tr("Unzip the download and open {file} in FlowcyCut.", { file: "Northbound.flowcycut" })}>
      <Download size={16} aria-hidden />
      <span>{tr("Download project")}</span>
      <span>{tr("Project")}</span>
    </a>
  );

  return (
    <section ref={track} className={styles.track} style={{ "--length": filmLength } as React.CSSProperties}
      aria-label="FlowcyCut">
      {audioError && <p className={styles.audioError} role="status">{tr("Audio couldn’t play. Please try again.")}</p>}
      <span id="features" className={styles.anchor} style={{ "--at": 1.35 } as React.CSSProperties} />
      <div ref={stage} className={styles.stage}>
        <div data-part="gate" className={styles.gate} aria-hidden="true">
          <div ref={screen} className={styles.film} />
          <div data-part="shade" className={styles.shade} />
          <div className={styles.grain} />
        </div>
        <div ref={slot} className={styles.slot} />

        <div data-part="opening" className={styles.opening}>
          <h1>{tr("Your story.")}<br />{tr("Your cut.")}</h1>
          <div>
            <p>{tr("Storyboard scenes, build sets in 3D, cut, score, and go live, with an AI assistant built into your timeline.")}</p>
            <div className={styles.openingActions}>
              {children}
              {soundButton}
              {projectDownload}
            </div>
          </div>
        </div>

        {scenes.map(({ id, still, alt, line, title, text }) => (
          <article key={id} data-part="scene" className={styles.scene}>
            <Image className={styles.still} src={still} alt={tr(alt)} unoptimized
              {...stillSize(still)} />
            {line && <p className={styles.line} data-caption={line === beachLine || undefined}>“{tr(line)}”</p>}
            <div className={styles.title}>
              <h2>{tr(title)}</h2>
              <p>{tr(text)}</p>
            </div>
          </article>
        ))}
        <p data-part="ending" className={styles.ending}>{tr(lastLine.text)}</p>
        <button type="button" data-part="more" className={styles.more}
          onClick={() => track.current!.nextElementSibling?.scrollIntoView({ behavior: "smooth" })}>
          {tr("Keep scrolling")}
          <ChevronDown size={18} aria-hidden />
        </button>

        <div className={styles.transport}>
          <button className={styles.play} onClick={togglePlaying} aria-label={playing ? tr("Pause film") : tr("Play film")}>
            {playing ? <Pause size={14} fill="currentColor" /> : <Play size={14} fill="currentColor" />}
          </button>
          <div className={styles.strip}>
            {clips.map(({ from, still, label }, i) => (
              <div key={from} data-part="clip"
                style={{
                  flexGrow: (clips[i + 1]?.from ?? filmLength) - from,
                  "--still": `url(/videos/${still}.webp)`,
                } as React.CSSProperties}>{label && translateLabel(label)}</div>
            ))}
            <div data-part="playhead" className={styles.playhead} />
            <input ref={scrubber} type="range" min="0" max={filmLength} step="any" defaultValue="0"
              aria-label={tr("Scrub through the film")} onChange={event => seek(track.current!, stage.current!, event.currentTarget.valueAsNumber)} />
          </div>
          {soundButton}
          {projectDownload}
        </div>
      </div>
    </section>
  );
}
