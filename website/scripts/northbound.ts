/** Stage the self-contained MotionSwift library. The website creates the ZIP on request. */
import { execFileSync } from "node:child_process";
import { lstat, readFile } from "node:fs/promises";
import { join } from "node:path";
import { digest, maxLibraryBytes, sourceKey } from "../lib/film/northbound";
import { createPresignedUpload } from "../lib/storage/s3";

const source = process.argv[2];
if (!source || !/\.(flowcycut|rxfilmstudio)\/?$/i.test(source)) {
  throw new Error("Usage: bun --conditions=react-server scripts/northbound.ts <closed Northbound film> [--publish]");
}
const path = join(source, "Library.store");
const stat = await lstat(path);
if (!stat.isFile() || stat.size > maxLibraryBytes) throw new Error("Expected a small native library");
if ((await lstat(path + "-wal").catch(() => null))?.size) {
  throw new Error("Close and checkpoint the film before publishing");
}
const data = await readFile(path);
if (data.includes("/Users/") || data.includes("/var/folders/") || data.includes("file://")) {
  throw new Error("Remove local paths before publishing");
}
const counts = execFileSync("sqlite3", ["-readonly", path, `
  SELECT (SELECT count(*) FROM ZSEQUENCEPROJECT),
         (SELECT count(*) FROM ZIMPORTEDASSET),
         count(*),
         count(CASE WHEN ZCOMPOSITIONSOURCE LIKE '%useCurrentFrame(%'
                     AND ZCOMPOSITIONSOURCE LIKE '%MyComposition%'
                     AND ZCOMPOSITIONSOURCE LIKE '%@remotion/three%'
                     AND ZCOMPOSITIONSOURCE LIKE '%<ThreeCanvas%'
                     AND ZCOMPOSITIONSOURCE LIKE '%<mesh%'
                     AND ZCOMPOSITIONSOURCE NOT LIKE '%<svg%'
                     AND ZCOMPOSITIONSOURCE NOT LIKE '%image/svg+xml%'
                     AND ZCOMPOSITIONSOURCE NOT LIKE '%staticFile(%'
                     AND ZCOMPOSITIONSOURCE NOT LIKE '%<Video%'
                     AND ZCOMPOSITIONSOURCE NOT LIKE '%<OffthreadVideo%'
                    THEN 1 END),
         count(CASE WHEN ZCOMPOSITIONSOURCE LIKE '%<RenderTexture %'
                     AND ZCOMPOSITIONSOURCE LIKE '%emissiveShader=%'
                    THEN 1 END)
  FROM ZREMOTIONPROJECT;`], { encoding: "utf8" }).trim();
if (counts !== "2|0|18|18|11") {
  throw new Error("Expected two sequences and 18 editable ThreeCanvas scenes, including 11 with live monitor feeds");
}
const revision = digest(data);
console.log("Northbound revision", revision);
if (process.argv.includes("--publish")) {
  const { uploadURL, headers } = await createPresignedUpload({
    key: sourceKey(revision), sizeBytes: data.length, contentType: "application/octet-stream",
  });
  const response = await fetch(uploadURL, { method: "PUT", headers, body: data });
  if (!response.ok) throw new Error(`Northbound upload failed (${response.status})`);
  console.log("Staged Northbound library", data.length, "bytes");
}
