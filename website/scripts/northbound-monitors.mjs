/**
 * Upgrade the reviewed Northbound download to live monitor feeds. The result is
 * another self-contained FlowcyCut project with editable TSX in Library.store.
 * bun --conditions=react-server scripts/northbound-monitors.mjs <original.flowcycut> <new.flowcycut.zip>
 */
import { Database } from "bun:sqlite";
import { readFile, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { createArchive, digest, maxLibraryBytes } from "../lib/film/northbound";

const [, , source, output] = process.argv;
if (!source || !output?.endsWith(".flowcycut.zip")) throw Error("Expected the original project folder and a new .flowcycut.zip path");
const path = join(source, "Library.store");
if ((await stat(path + "-wal").catch(() => null))?.size) throw Error("Use an unopened copy of Northbound");
const data = await readFile(path);
// Source locations and declarations below are specific to this reviewed revision.
if (digest(data) !== "c3cc7d703f1f170042d317127750f41e0501bcf2cefc3c7ebf85479b72ba0d1d") {
  throw Error("Expected the original Northbound sample. Edited projects are never migrated in place.");
}

// The composition already contains frameAt and PlaceName. Inline the rest of the
// browser module verbatim so the archive works offline in the portable compiler.
const shared = (await readFile(new URL("../app/movie/world/monitor.ts", import.meta.url), "utf8"))
  .replace(/^import .*;$/gm, "").replace(/^export /gm, "");

const screen = `
class Screen {
  mesh = new Group();
  constructor(public feeds: Feeds) {}
  show(name: PlaceName, width: number, height: number, on = 1) {
    const {crop, power} = monitorSettings(name, width, height, on);
    this.mesh.scale.set(width, height, 1);
    const uniforms = {uFeed: {value: name}, uCrop: {value: crop}, uPower: {value: power}};
    this.mesh.surface = () => <mesh>
      <planeGeometry args={[1,1]}/>
      <meshStandardMaterial color={[.004,.004,.005]} roughness={.09}
        emissiveShader={{uniforms, fragmentShader: feedUniforms + " void main(){ " + feedEmission + " }"}}/>
    </mesh>;
  }
}

function MonitorFeeds({shot,t}: {shot: Shot, t: number}) {
  if (shot !== "live" && shot !== "sound" && shot !== "edit") return null;
  return <>{places.filter(name => shot !== "live" || name !== "shore").map(name => {
    const f = monitorFrame(name, t, t);
    return <RenderTexture key={name} name={name} width={feedSize.width} height={feedSize.height}>
      <Camera shot={name} f={f} feed/>
      {name === "road" ? <Road t={t} f={f}/> : name === "rain" ? <Rain t={t} f={f}/> :
       name === "shore" ? <Shore t={t} f={f}/> : <Coast t={t} f={f} dark={name === "beacon"}/>}
    </RenderTexture>;
  })}</>;
}
`;

const db = Database.deserialize(data);
const rows = db.query("SELECT Z_PK AS id, ZNAME AS name, ZCOMPOSITIONSOURCE AS code FROM ZREMOTIONPROJECT").all();
const update = db.query("UPDATE ZREMOTIONPROJECT SET ZCOMPOSITIONSOURCE = ? WHERE Z_PK = ?");
function fromShot(name, start, end) {
  const { code } = rows.find(row => row.name === name);
  const first = code.indexOf(start), last = end ? code.indexOf(end, first) : code.length;
  if (first < 0 || last <= first) throw Error("Missing scene source for " + name);
  return "\n" + code.slice(first, last).trim() + "\n";
}

// Reuse the project's original 3D shots and shared mesh helpers. Each room
// already contains the locations that appear during its full-screen cuts.
const sections = [
  ["type SkyLook=", fromShot("Last Light", "type SkyLook=", "const evening:")],
  ["function Coast(", fromShot("Last Light", "const evening:")],
  ["function Road(", fromShot("The Pass", "const dusk:")],
  ["function Shore(", fromShot("Black Sand", "const morning:")],
  ["function Rain(", fromShot("Rainfall", "function Rain(")],
];
const rooms = rows.filter(({ code }) => code.includes("class Screen {"));
if (rooms.length !== 11) throw Error("Expected 11 room compositions");
db.transaction(() => {
  for (const { id, code } of rooms) {
    let result = code
      .replace("import {ThreeCanvas}", "import {ThreeCanvas,RenderTexture}")
      .replace("      <Camera shot={shot}", "      <MonitorFeeds shot={shot} t={t}/>\n      <Camera shot={shot}")
      .replace("function Camera({shot,f}:{shot:Shot,f:number})", "function Camera({shot,f,feed=false}:{shot:Shot,f:number,feed?:boolean})")
      // Web cameras cover a 36mm-wide gate. The main shot has additional vertical overscan.
      .replace("Math.atan(1264*18/", "Math.atan(feed ? 18*feedSize.height/(feedSize.width*lens) : 1264*18/")
      .replace("},[camera,shot,f]);", "},[camera,shot,f,feed]);")
      .replace(/class Screen \{[\s\S]*?(?=function shell\()/, () => shared + screen);
    for (const [marker, body] of sections) if (!result.includes(marker)) result += body;
    update.run(result, id);
  }
})();
db.run("VACUUM");
if (db.query("PRAGMA integrity_check").get().integrity_check !== "ok") throw Error("Invalid updated library");
const library = db.serialize();
db.close();
if (library.length > maxLibraryBytes) throw Error("Updated library exceeds download size limit");
await writeFile(output, createArchive(library), { flag: "wx" });
console.log("Updated", rooms.length, "room compositions. Northbound revision", digest(library));
