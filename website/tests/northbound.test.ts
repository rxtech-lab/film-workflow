import { strFromU8, unzipSync } from "fflate";
import { describe, expect, it, vi } from "vitest";
import { GET } from "@/app/api/v1/film/northbound/route";
import * as northbound from "@/lib/film/northbound";

vi.mock("server-only", () => ({}));
const storage = vi.hoisted(() => ({ getObjectBytes: vi.fn() }));
vi.mock("@/lib/storage/s3", () => storage);

const bytes = Buffer.from("test library containing MotionSwift source");
const download = (query = "") => GET(new Request("https://cut.test/api/v1/film/northbound" + query));

describe("homepage film download", () => {
  it("only accepts the reviewed library and bounds its size", async () => {
    storage.getObjectBytes.mockResolvedValue({ bytes });
    const revision = northbound.digest(bytes);
    expect(await northbound.loadLibrary(revision)).toEqual(bytes);
    expect(storage.getObjectBytes).toHaveBeenCalledWith(northbound.sourceKey(revision), northbound.maxLibraryBytes);
    await expect(northbound.loadLibrary("wrong")).rejects.toThrow("library mismatch");
  });

  it("rejects unknown extensions before reading storage", async () => {
    storage.getObjectBytes.mockClear();
    expect((await download("?extension=zip")).status).toBe(400);
    expect(storage.getObjectBytes).not.toHaveBeenCalled();
  });

  it("retries failed reads and serves a source-only .flowcycut package even for older links", async () => {
    const read = vi.spyOn(northbound, "loadLibrary")
      .mockRejectedValueOnce(new Error("library mismatch"))
      .mockResolvedValue(bytes);
    const response = await download();
    expect(response.status).toBe(503);
    expect(response.headers.get("retry-after")).toBe("60");
    const responses = await Promise.all([download(), download("?extension=flowcycut"), download("?extension=rxfilmstudio")]);
    expect(read).toHaveBeenCalledTimes(2);
    read.mockRestore();
    const ids = await Promise.all(responses.map(async res => {
      expect(res.status).toBe(200);
      expect(res.headers.get("Content-Type")).toBe("application/zip");
      expect(res.headers.get("Content-Disposition")).toBe('attachment; filename="Northbound.flowcycut.zip"');
      expect(res.headers.get("Cache-Control")).toBe("no-store");
      const root = "Northbound.flowcycut/";
      const entries = unzipSync(new Uint8Array(await res.arrayBuffer()));
      expect(Object.keys(entries).sort()).toEqual([root + "Document.json", root + "Library.store"]);
      expect(Buffer.from(entries[root + "Library.store"])).toEqual(bytes);
      const metadata = JSON.parse(strFromU8(entries[root + "Document.json"]));
      expect(metadata).toMatchObject({ formatVersion: 2, mode: "video", id: expect.stringMatching(/^[A-F0-9-]{36}$/) });
      return metadata.id;
    }));
    expect(new Set(ids).size).toBe(3);
  });
});
