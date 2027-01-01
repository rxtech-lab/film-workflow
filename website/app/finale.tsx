"use client";

import { useEffect, useRef } from "react";
import { facingAt, hasParted } from "./film-script";
import { Projector } from "./projector";
import styles from "./home.module.css";

/**
 * The closing picture: the lighthouse, live, cut in two by the blade. Scrolling turns its lamp
 * until it shines at the viewer. The film's own projector draws it, and each half shows a copy.
 */
export function Finale() {
  const cut = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const picture = cut.current!, section = picture.closest("section")!;
    const halves = [...picture.querySelectorAll("canvas")].map(canvas => canvas.getContext("2d", { alpha: false })!);
    let clock = 0, at = -1, previous = 0, request = 0, drawn = "";

    function tick(now: number) {
      request = requestAnimationFrame(tick);
      const { top, height } = section.getBoundingClientRect(), { clientWidth, clientHeight } = picture, gap = previous ? now - previous : 0;
      previous = now;
      if (hasParted(top, height, clientHeight)) return;
      const goal = facingAt(top, height, clientHeight), step = goal - at;
      // Trail the scroll slightly, as the film does.
      at = at < 0 || Math.abs(step) < 0.0004 ? goal : at + step * (1 - Math.exp(-gap / 95));
      clock += Math.min(100, gap) / 1000;
      Projector.current?.pace(gap);
      // The lamp gets every frame. While it rests, the water keeps running at 30 a second.
      const next = `${at}:${at === goal ? Math.floor(clock * 30) : clock}:${clientWidth}x${clientHeight}`;
      if (next === drawn) return;
      const source = Projector.current?.drawFinale(at, clock, clientWidth, clientHeight);
      if (!source) return;
      for (const half of halves) {
        const { canvas } = half;
        if (canvas.width !== source.width || canvas.height !== source.height) Object.assign(canvas, { width: source.width, height: source.height });
        half.drawImage(source, 0, 0);
      }
      drawn = next;
      picture.dataset.showing = "";
    }

    // Start a screen early, so the lighthouse is ready when it scrolls into view. Without motion
    // the picture is not displayed, and never counts as visible.
    const near = new IntersectionObserver(([entry]) => {
      cancelAnimationFrame(request);
      previous = 0;
      if (entry.isIntersecting) request = requestAnimationFrame(tick);
    }, { rootMargin: "100% 0px" });
    near.observe(picture);
    return () => {
      near.disconnect();
      cancelAnimationFrame(request);
    };
  }, []);

  return (
    <div ref={cut} className={styles.cut} aria-hidden="true">
      <i><canvas /></i><i><canvas /></i><b />
    </div>
  );
}
