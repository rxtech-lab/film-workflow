/**
 * Turns the rendered frames in film/frames into what the landing page loads. film/render.sh runs both steps.
 *
 *   bun scripts/film.ts loop   makes each location's 96 frames into an 84-frame loop
 *   bun scripts/film.ts pack   writes public/film/<shot>.film, the stills, and app/movie/marks.json
 *
 * Add a folder to read frames from somewhere else, such as a small draft.
 *
 * A .film file is the shot's WebP frames, one after another. Its sizes are in marks.json.
 */
import { mkdir, readdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import sharp from "sharp";

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), ".."), frames = path.resolve(process.argv[3] ?? path.join(root, "film/frames"));
const places = ["coast", "shore", "road", "rain", "beacon"], span = 84, fade = 12;
const lengths: Record<string, number> = { edit: 192, sound: 40, set: 64, live: 84 };
const file = (folder: string, i: number, type = "png") => path.join(frames, folder, `${String(i).padStart(4, "0")}.${type}`);

/** Dissolves the end of a shot into its start, so it plays round without a jump. */
async function loop(place: string, shape: string) {
  await mkdir(path.join(frames, "loop", place + shape), { recursive: true });
  for (let i = 0; i < span; i++) {
    const to = file(`loop/${place}${shape}`, i), from = file(place + shape, i);
    if (i >= fade) { await writeFile(to, await readFile(from)); continue; }
    const [head, tail] = await Promise.all([from, file(place + shape, span + i)].map(name => sharp(name).removeAlpha().raw().toBuffer({ resolveWithObject: true })));
    const share = i / fade, mixed = Buffer.from(head.data.map((value, k) => Math.round(value * share + tail.data[k] * (1 - share))));
    await sharp(mixed, { raw: head.info }).png().toFile(to);
  }
}

async function pack(name: string, folder: string, length: number) {
  const names = (await readdir(path.join(frames, folder))).filter(entry => entry.endsWith(".png")).sort();
  if (names.length !== length) throw Error(`${folder} has ${names.length} of ${length} frames. Run film/render.sh to finish it.`);
  const pictures: Buffer[] = [];
  for (let i = 0; i < names.length; i += 8) {
    pictures.push(...await Promise.all(names.slice(i, i + 8).map(entry =>
      sharp(path.join(frames, folder, entry)).removeAlpha().webp({ quality: 62, effort: 5, smartSubsample: true }).toBuffer())));
  }
  await writeFile(path.join(root, "public/film", `${name}.film`), Buffer.concat(pictures));
  // Where things in the picture are, for the labels drawn over it.
  const marks: Record<string, [number, number][]> = {};
  if (!folder.startsWith("loop/")) for (let i = 0; i < names.length; i++) {
    const spots = JSON.parse(await readFile(file(folder, i, "json"), "utf8").catch(() => "{}")) as Record<string, [number, number]>;
    for (const [key, spot] of Object.entries(spots)) (marks[key] ??= []).push(spot);
  }
  return { sizes: pictures.map(picture => picture.length), marks };
}

const command = process.argv[2];
if (command === "loop") {
  for (const shape of ["", "-tall"]) await Promise.all(places.map(place => loop(place, shape)));
} else if (command === "pack") {
  await mkdir(path.join(root, "public/film"), { recursive: true });
  const reels: Record<string, Awaited<ReturnType<typeof pack>>> = {};
  for (const shape of ["", "-tall"]) for (const shot of [...places, "edit", "sound", "set", "live"]) {
    const folder = places.includes(shot) ? `loop/${shot}${shape}` : shot + shape;
    reels[shot + shape] = await pack(shot + shape, folder, lengths[shot] ?? span);
    console.log(shot + shape, `${(reels[shot + shape].sizes.reduce((sum, size) => sum + size, 0) / 1e6).toFixed(1)} MB`);
  }
  await writeFile(path.join(root, "app/movie/marks.json"), JSON.stringify(reels));
  // The stills on the page, and the picture shared with links.
  const still = (from: string, i: number, to: string) => sharp(file(from, i)).resize(1600, 900).webp({ quality: 84 }).toFile(path.join(root, "public", to));
  await Promise.all([
    still("loop/coast", 30, "videos/coast.webp"), still("loop/shore", 60, "videos/shore.webp"), still("loop/road", 34, "videos/road.webp"),
    still("loop/rain", 40, "videos/rain.webp"), still("loop/beacon", 40, "videos/lighthouse.webp"), still("edit", 118, "images/animatic.webp"),
  ]);
  const { width, height } = await sharp(path.join(root, "public/videos/coast-share.jpg")).metadata();
  await writeFile(path.join(root, "public/videos/coast-share.jpg"), await sharp(file("loop/coast", 30)).resize(width, height, { fit: "cover" }).jpeg({ quality: 86 }).toBuffer());
} else {
  console.error("Usage: bun scripts/film.ts loop|pack");
  process.exit(1);
}
