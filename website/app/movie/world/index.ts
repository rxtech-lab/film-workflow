import { PerspectiveCamera, Vector4, type WebGLRenderTarget } from "three";
import { frameAt, reels, type Shot } from "../cues";
import type { Stage } from "../stage";
import { Engine, type Place, target } from "./engine";
import { aim, viewOf } from "./poses";
import { feedSize, monitorFrame } from "./monitor";
import { places, type Feeds, type PlaceName } from "./room";

/** What is on screen: one shot, or a dissolve or wipe from one to another. */
export interface Cut { under: Shot; over?: Shot; mixed: number; wiped?: boolean }

const isPlace = (shot: Shot): shot is PlaceName => (places as readonly Shot[]).includes(shot);
/** Shown in full, a place is framed exactly as a screen in the room shows it when the camera is up close. */
const PLACE_ZOOM = 1.03;

/** Every scene of the movie, live. Scenes are built one after another while the page is in use. */
export class World {
  private engine: Engine;
  private ready = new Map<string, Place>();
  private building?: Promise<void>;
  private images = Object.fromEntries(places.map(name => [name, target(feedSize.width, feedSize.height, 4, true)])) as Record<PlaceName, WebGLRenderTarget>;
  private feeds = Object.fromEntries(places.map(name => [name, this.images[name].texture])) as Feeds;
  private cameras = [0, 1, 2].map(() => new PerspectiveCamera(35, 1, 0.1, 5000));
  private turn = 0;
  private gone = false;

  constructor(canvas: HTMLCanvasElement, private failed: () => void) { this.engine = new Engine(canvas); }

  private key(shot: Shot, tall: boolean) { return isPlace(shot) || shot === "set" ? shot : `${shot}${tall ? "-tall" : ""}`; }

  private async make(shot: Shot, tall: boolean) {
    const add = async (name: Shot, place: Place) => {
      const f = name === "edit" ? 130 : 0;
      await this.engine.warm({ place, camera: aim(new PerspectiveCamera(35, 1, 0.1, 5000), viewOf(name, f, tall), { region: { x: 0, y: 0, width: 16, height: 9 }, width: 16, height: 9, tall }), f });
      this.ready.set(this.key(name, tall), place);
    };
    switch (shot) {
      case "coast": case "beacon": return add(shot, await (await import("./coast")).coast(shot === "beacon"));
      case "shore": return add(shot, await (await import("./shore")).shore());
      case "road": return add(shot, await (await import("./road")).road());
      case "rain": return add(shot, (await import("./rain")).rain());
      case "set": return add(shot, await (await import("./set")).set());
      case "live": return add(shot, await (await import("./room")).live(tall, this.feeds));
      case "edit": case "sound": {
        const { edit, sound } = await (await import("./room")).cutting(tall, this.feeds);
        await add("edit", edit);
        this.ready.set(this.key("sound", tall), sound);
      }
    }
  }

  /** Whether a scene is being built, which can hold up a frame or two. */
  get busy() { return !!this.building; }

  /** Builds the next missing scene, nearest to the scroll position first. */
  prepare(at: number, tall: boolean) {
    if (this.building || this.gone) return;
    const far = ({ from, to }: { from: number; to: number }) => at < from ? from - at : at > to ? (at - to) * 2 : 0;
    const next = [...reels].sort((a, b) => far(a) - far(b)).flatMap(({ shot }) => shot === "edit" || shot === "sound" ? [shot, ...places] : shot === "live" ? [shot, "coast", "beacon", "road", "rain"] as Shot[] : [shot]).find(shot => !this.ready.has(this.key(shot, tall)));
    if (!next) return;
    this.building = this.make(next, tall).then(() => { this.building = undefined; }, error => { if (!this.gone) { console.error(error); this.failed(); } });
  }

  /** Whether everything on screen at this moment can be drawn. */
  has({ under, over }: Cut, tall: boolean) { return [under, over].every(shot => !shot || this.ready.has(this.key(shot, tall))); }

  /** Draws the frame. Screens in the room show the places as they are now. */
  draw({ under, over, mixed, wiped }: Cut, at: number, t: number, stage: Stage) {
    const { engine } = this, { width, height, tall } = stage;
    engine.setSize(width, height);
    const rooms = [under, over].filter(shot => shot === "edit" || shot === "sound" || shot === "live");
    if (rooms.length) this.refresh(rooms[0]!, at, t);
    const cut = (shot: Shot, i: number) => {
      const f = frameAt(shot, at);
      return { place: this.ready.get(this.key(shot, tall))!, camera: aim(this.cameras[i], viewOf(shot, f, tall), stage, isPlace(shot) ? PLACE_ZOOM : 1), f };
    };
    engine.frame(cut(under, 0), over && cut(over, 1), mixed, !!wiped, t, new Vector4(0, 0, 1, 1));
  }

  /** Draws the lighthouse on its own, its lamp turned toward the viewer by `facing`, from 0 to 1. */
  drawFinale(facing: number, t: number, stage: Stage) {
    const place = this.ready.get(this.key("beacon", stage.tall))!, f = facing * 0.45;
    this.engine.setSize(stage.width, stage.height);
    place.facing = facing;
    try {
      this.engine.frame({ place, camera: aim(this.cameras[0], viewOf("beacon", f, stage.tall), stage), f }, undefined, 0, false, t, new Vector4(0, 0, 1, 1));
    } finally { place.facing = undefined; }
  }

  /** Updates the screen the camera is up against, and one of the others in turn. */
  private refresh(room: Shot, at: number, t: number) {
    const f = frameAt(room, at), close: PlaceName | undefined = room === "edit" ? f < 34 ? "coast" : f > 150 ? "shore" : undefined : room === "sound" ? f < 24 ? "rain" : undefined : f < 34 || f > 64 ? "beacon" : f < 50 ? "road" : "coast";
    const seen = (room === "live" ? places.filter(name => name !== "shore") : places).filter(name => name !== close && this.ready.has(name));
    const draw = (name: PlaceName) => {
      const place = this.ready.get(name);
      if (!place) return;
      // Between its own scenes, the drive plays on the monitors as a loop.
      const g = monitorFrame(name, at, t), stage = { region: { x: 0, y: 0, ...feedSize }, ...feedSize, tall: false };
      this.engine.picture({ place, camera: aim(this.cameras[2], viewOf(name, g, false), stage), f: g }, t, this.images[name]);
    };
    if (close) draw(close);
    if (seen.length) draw(seen[this.turn++ % seen.length]);
  }

  dispose() {
    this.gone = true;
    Object.values(this.images).forEach(image => image.dispose());
    this.engine.dispose();
  }
}
