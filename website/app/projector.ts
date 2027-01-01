import type { Project, Renderer } from "@motionswift/wasm";
import { isTall } from "./film-script";
import { movieLength } from "./movie/cues";
import type { World } from "./movie/world";
import type { Box, Stage } from "./movie/stage";

/** Canvas pixels for the 3D scenes, best first. A device that falls behind steps down. */
const budgets = [5_400_000, 3_200_000, 1_900_000, 1_100_000, 600_000];
/** Canvas pixels for the words and lines above them. */
const overlayBudget = 3_600_000;

export interface View {
  /** The stage, in CSS pixels. */
  width: number;
  height: number;
  /** The part of it clear of the bar and the titles, where the camera is aimed. The picture fills the rest too. */
  region: Box;
  tall: boolean;
}

/**
 * Plays the movie. three.js draws the scenes live on one canvas, and MotionSwift draws the
 * captions, labels and waveforms on a clear canvas above it: each frame is a one-frame
 * MotionSwift project.
 */
export class Projector {
  /** The one on the page. The closing picture borrows it, so the page builds the lighthouse only once. */
  static current?: Projector;
  /** Whether the live scenes are on screen, in place of a still. */
  showing = false;
  /** Changes when the picture has to be drawn again although nothing moved. */
  stamp = 0;
  private world?: World;
  private movie?: typeof import("./movie/movie");
  private wasm?: typeof import("@motionswift/wasm");
  private notes = document.createElement("canvas");
  private renderer?: Renderer;
  private release?: AbortController;
  private size = "";
  private revision = 0;
  private busy = false;
  private restUntil = 0;
  private budget = matchMedia("(pointer: coarse)").matches ? 2 : 0;
  private late = 0;
  /** Whether anything has been drawn yet. */
  private started = false;

  private canvas = document.createElement("canvas");

  constructor(private host: HTMLElement, private style: Pick<Stage, "font" | "translate" | "caption">, private signal: AbortSignal) {
    const { canvas } = this;
    Projector.current = this;
    this.notes.hidden = true;
    host.replaceChildren(canvas, this.notes);
    canvas.addEventListener("webglcontextlost", () => this.fail(new Error("The WebGL context was lost.")), { signal });
    signal.addEventListener("abort", () => this.close(), { once: true });
    Promise.all([import("./movie/world"), import("./movie/movie")]).then(([{ World }, movie]) => {
      if (signal.aborted) return;
      this.world = new World(canvas, () => this.fail(new Error("A scene could not be built.")));
      this.movie = movie;
      this.stamp++;
    }).catch(this.fail);
    // The scenes still play if the words cannot be drawn.
    import("@motionswift/wasm").then(wasm => {
      if (signal.aborted) return;
      this.wasm = wasm;
      this.host.dataset.annotations = "";
      this.stamp++;
    }).catch(console.error);
  }

  private close() {
    if (Projector.current === this) Projector.current = undefined;
    this.release?.abort();
    this.renderer = undefined;
    this.world?.dispose();
    this.world = undefined;
    this.showing = false;
    delete this.host.dataset.showing;
    delete this.host.dataset.annotations;
  }
  /** Leaves the still behind the film to stand in for it. */
  private fail = (error: unknown) => {
    if (this.signal.aborted) return;
    console.error(error);
    this.close();
  };

  /** Watches how long frames take, and lowers the resolution when they keep coming late. */
  pace(gap: number) {
    if (!this.started || !this.world || this.world.busy || gap > 250) return;
    this.late = Math.max(0, this.late + (gap > 24 ? 1 : -0.5));
    if (this.late > 24 && this.budget < budgets.length - 1) { this.budget++; this.late = 0; this.stamp++; }
  }

  private stage({ width, height, region, tall }: View, pixels: number): Stage {
    const scale = Math.min(Math.sqrt(pixels / (width * height)), window.devicePixelRatio || 1);
    return { ...this.style, width: Math.round(width * scale), height: Math.round(height * scale), scale, tall, region: { x: region.x * scale, y: region.y * scale, width: region.width * scale, height: region.height * scale } };
  }

  /** Draws a frame. Returns false when its scene is still being built, and leaves the last picture up. */
  draw(at: number, time: number, view: View, now: number) {
    const { world, movie } = this;
    if (!world || !movie) return false;
    world.prepare(at, view.tall);
    const cut = movie.cutAt(at, view.tall);
    if (!world.has(cut, view.tall)) return false;
    try { world.draw(cut, at, time, this.stage(view, budgets[this.budget])); } catch (error) { this.fail(error); return false; }
    this.started = true;
    if (!this.showing) { this.showing = true; this.host.dataset.showing = ""; }
    if (this.wasm && !this.busy && now >= this.restUntil) this.annotate(at, time, view);
    return true;
  }

  /**
   * Draws the closing picture while the film is out of sight, its lamp turned toward the viewer by
   * `facing`. Returns the canvas to copy it from, or nothing while the lighthouse is still being built.
   */
  drawFinale(facing: number, time: number, width: number, height: number) {
    const { world } = this, tall = isTall(width / height);
    if (!world) return;
    if (!world.has({ under: "beacon", mixed: 0 }, tall)) { world.prepare(movieLength, tall); return; }
    const view = { width, height, tall, region: { x: 0, y: 0, width, height } };
    try { world.drawFinale(facing, time, this.stage(view, budgets[this.budget])); } catch (error) { this.fail(error); return; }
    this.started = true;
    // The film has to draw over this when it comes back.
    this.stamp++;
    return this.canvas;
  }

  private annotate(at: number, time: number, view: View) {
    const stage = this.stage(view, overlayBudget), layers = this.movie!.notes(at, time, stage);
    if (!layers.length) { this.notes.hidden = true; return; }
    const started = performance.now();
    this.busy = true;
    this.write(layers, stage).then(() => { this.notes.hidden = false; }).catch(error => {
      if (!this.signal.aborted) {
        console.error(error);
        this.wasm = undefined;
        this.notes.hidden = true;
        delete this.host.dataset.annotations;
      }
    }).finally(() => {
      // Leave some of the main thread free, so words drop frames before scrolling does.
      const done = performance.now();
      this.restUntil = done + (done - started) * 0.4;
      this.busy = false;
    });
  }

  private async write(layers: ReturnType<typeof import("./movie/movie").notes>, { width, height }: Stage) {
    const project: Project = {
      version: 1, id: "northbound", name: "Northbound", width, height, fps: 24, revision: ++this.revision, playhead: 0, assets: [],
      scenes: [{
        id: "frame", name: "frame", composition: "Blank", duration: 1, background: "#000000",
        layers: layers.map((layer, i) => ({ ...layer, id: `${i}`, name: "", from: 0, duration: 1, expressions: {} })),
      }],
    };
    const size = `${width}x${height}`;
    if (size === this.size && this.renderer) this.renderer.applyRevision(project);
    else {
      this.release?.abort();
      const release = this.release = new AbortController();
      if (this.signal.aborted) release.abort();
      this.renderer = await this.wasm!.loadProject(project, { signal: release.signal, transparentBackground: true });
      this.size = size;
    }
    await this.renderer.renderFrame(this.notes, 0);
  }
}
