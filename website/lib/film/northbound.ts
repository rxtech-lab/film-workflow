import "server-only";

import { createHash, randomUUID } from "node:crypto";
import { strToU8, zipSync } from "fflate";
import { getObjectBytes } from "@/lib/storage/s3";

// FlowcyCut scaffolds each scene from the MotionSwift TSX in the native library.
export const maxLibraryBytes = 3 * 1024 * 1024;
export const sourceKey = (revision: string) => `samples/northbound/sources/${revision}/Library.store`;

export function digest(data: Uint8Array) {
  return createHash("sha256").update(data).digest("hex");
}

export async function loadLibrary(revision: string) {
  const { bytes } = await getObjectBytes(sourceKey(revision), maxLibraryBytes);
  if (digest(bytes) !== revision) throw new Error("Northbound library mismatch");
  return bytes;
}

export const projectName = "Northbound.flowcycut";

export function createArchive(library: Uint8Array) {
  const document = {
    id: randomUUID().toUpperCase(),
    formatVersion: 2,
    mode: "video",
    createdAt: new Date().toISOString().slice(0, 19) + "Z",
    appVersion: "1.18.0",
  };
  return zipSync({
    [`${projectName}/Document.json`]: strToU8(JSON.stringify(document)),
    [`${projectName}/Library.store`]: library,
  });
}
