"use client";
import { useEffect, useRef, useState } from "react";
import { PerspectiveCamera, Vector4 } from "three";
import { stageOf } from "./stage-of";
import { Engine } from "../../movie/world/engine";
import { aim, viewOf } from "../../movie/world/poses";
import { placeOf } from "./places";

export default function Lab() {
  const canvas = useRef<HTMLCanvasElement>(null), [note, say] = useState("");
  useEffect(() => {
    const q = new URLSearchParams(location.search), shot = (q.get("shot") ?? "coast") as never, f = Number(q.get("f") ?? 0), t = Number(q.get("t") ?? 3), live = q.has("live");
    const said: string[] = [], keep = console.error;
    console.error = (...a) => { said.push(a.map(String).join(" ").slice(0, 1800)); say(said.join("\n")); keep(...a); };
    let id = 0, on = true;
    (async () => {
      const w = q.has("tall") ? 390 : 1440, h = q.has("tall") ? 844 : 900, scale = Number(q.get("scale") ?? 1), stage = stageOf(w, h), engine = new Engine(canvas.current!);
      const a = performance.now(), place = await placeOf(shot), b = performance.now(), camera = new PerspectiveCamera(35, 1, 0.1, 5000), r = stage.region;
      engine.setSize(w * scale, h * scale);
      const region = new Vector4(r.x / w, 1 - (r.y + r.height) / h, r.width / w, r.height / h);
      const draw = (time: number) => { aim(camera, viewOf(shot, f, stage.tall), stage); engine.frame({ place, camera, f }, undefined, 0, false, time, region); };
      draw(t);
      const px = new Uint8Array(4), gl = engine.renderer.getContext(); gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, px);
      const c = performance.now(); draw(t); gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, px);
      say(`built ${Math.round(b - a)} ms, first ${Math.round(c - b)} ms, next ${Math.round(performance.now() - c)} ms, ${engine.renderer.info.render.triangles} tris\n${said.join("\n")}`);
      const loop = (now: number) => { if (!on) return; draw(now / 1000); id = requestAnimationFrame(loop); };
      if (live) id = requestAnimationFrame(loop);
    })().catch(e => say(String(e.stack ?? e)));
    return () => { on = false; cancelAnimationFrame(id); console.error = keep; };
  }, []);
  return <main style={{ background: "#000", minHeight: "100vh" }}><canvas ref={canvas} style={{ width: "100vw", display: "block" }} /><pre style={{ color: "#fff", whiteSpace: "pre-wrap", fontSize: 11, padding: 8 }}>{note}</pre></main>;
}
