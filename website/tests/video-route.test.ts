import { beforeEach, describe, expect, it, vi } from "vitest";

const { delegate, lookup, downloadURL } = vi.hoisted(() => ({
  delegate: vi.fn(), lookup: vi.fn(), downloadURL: vi.fn(),
}));
vi.mock("@/lib/auth/bearer", () => ({ requireApiUser: async () => ({ id: "user" }) }));
vi.mock("@/lib/db", () => ({
  db: { select: () => ({ from: () => ({ where: () => ({ limit: lookup }) }) }) },
}));
vi.mock("@/lib/db/schema", () => ({ aiJobs: {} }));
vi.mock("drizzle-orm", () => ({ eq: vi.fn(), and: vi.fn() }));
vi.mock("next/server", () => ({ after: vi.fn() }));
vi.mock("@/lib/ai/video-jobs", () => ({ pollVideoJob: vi.fn() }));
vi.mock("@/lib/storage/s3", () => ({ objectDownloadURL: downloadURL }));
vi.mock("@/lib/ai/flowcy-media", () => ({ flowcyMedia: delegate }));
vi.mock("@/lib/ai/http", () => ({
  aiRouteError: () => new Response(null, { status: 502 }),
  noStoreHeaders: () => ({ "Cache-Control": "private, no-store" }),
}));

import { GET } from "@/app/api/v1/jobs/[jobId]/route";
import { POST } from "@/app/api/v1/ai/videos/route";

beforeEach(() => vi.clearAllMocks());

describe("video submission compatibility", () => {
  it("forwards the original request and returns the Flowcy job handle", async () => {
    const request = new Request("https://www.rxfilm.app/api/v1/ai/videos", {
      method: "POST",
      headers: { authorization: "Bearer token", "idempotency-key": "same" },
      body: JSON.stringify({ model: "bytedance/seedance-2.5", first_frame: { object_key: "input" } }),
    });
    const accepted = Response.json({ job_id: "flowcy-one" }, { status: 202 });
    delegate.mockResolvedValueOnce(accepted);
    expect(await POST(request)).toBe(accepted);
    expect(delegate).toHaveBeenCalledWith(request, "/api/v1/ai/videos");
  });

  it("preserves Flowcy's subscription response for older apps", async () => {
    const denied = Response.json({ code: "flowcy_subscription_required" }, { status: 402 });
    delegate.mockResolvedValueOnce(denied);
    const request = new Request("https://www.rxfilm.app/api/v1/ai/videos", { method: "POST" });
    expect(await POST(request)).toBe(denied);
  });
});

describe("video polling compatibility", () => {
  const jobId = "flowcy-job";
  const request = new Request(`https://www.rxfilm.app/api/v1/jobs/${jobId}`);
  const context = { params: Promise.resolve({ jobId }) };

  it("polls Flowcy jobs without consulting Film job records", async () => {
    const response = Response.json({ id: jobId, status: "running" });
    delegate.mockResolvedValueOnce(response);
    expect(await GET(request, context)).toBe(response);
    expect(delegate).toHaveBeenCalledWith(request, `/api/v1/jobs/${jobId}`);
    expect(lookup).not.toHaveBeenCalled();
  });

  it("returns a stored result for a completed pre-migration Film job", async () => {
    const localId = "local-job";
    const key = "videos/user/local-job.mp4";
    const url = "https://cdn.example/clip.mp4";
    lookup.mockResolvedValueOnce([{ id: localId, status: "succeeded", progressPercent: 100, resultObjectKey: key }]);
    downloadURL.mockResolvedValueOnce(url);
    const response = await GET(new Request(`https://www.rxfilm.app/api/v1/jobs/${localId}`), {
      params: Promise.resolve({ jobId: localId }),
    });
    expect(await response.json()).toMatchObject({ id: localId, status: "succeeded", result_url: url });
    expect(downloadURL).toHaveBeenCalledWith(key);
    expect(delegate).not.toHaveBeenCalled();
  });
});
