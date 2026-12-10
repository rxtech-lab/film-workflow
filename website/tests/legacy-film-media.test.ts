import { beforeEach, describe, expect, it, vi } from "vitest";
import { POST as image } from "@/app/api/v1/ai/images/route";
import { POST as speech } from "@/app/api/v1/ai/speech/route";
import { flowcyMedia } from "@/lib/ai/flowcy-media";

vi.mock("server-only", () => ({}));

vi.mock("@/lib/ai/flowcy-media", () => ({ flowcyMedia: vi.fn() }));
vi.mock("@/lib/ai/http", () => ({ aiRouteError: vi.fn() }));

describe("Film compatibility routes", () => {
  beforeEach(() => vi.clearAllMocks());

  it.each([
    { name: "images", post: image, payload: { images: [{ b64_json: "aGVsbG8=", mime_type: "image/png" }] } },
    { name: "speech", post: speech, payload: { audio_base64: "aGVsbG8=", mime_type: "audio/wav", characters: 15 } },
  ])("streams $name from Flowcy in the installed client's response format", async ({ name, post, payload }) => {
    const json = JSON.stringify(payload);
    const body = new ReadableStream<Uint8Array>({
      start(controller) {
        for (const chunk of ["{", json.slice(1, 6), json.slice(6)]) controller.enqueue(new TextEncoder().encode(chunk));
        controller.close();
      },
    });
    vi.mocked(flowcyMedia).mockResolvedValue(new Response(body, { headers: { "content-type": "application/json" } }));
    const request = new Request("https://www.rxfilm.app/api/v1/ai/" + name, { method: "POST" });
    const result = await post(request);
    expect(flowcyMedia).toHaveBeenCalledWith(request, "/api/v1/ai/" + name);
    expect(await result.json()).toEqual({ ...payload, usage: { chargedPoints: 0, availablePoints: 0 } });
  });

  it("passes a Flowcy subscription denial through to the client", async () => {
    const denied = Response.json({ code: "flowcy_subscription_required" }, { status: 402 });
    vi.mocked(flowcyMedia).mockResolvedValue(denied);
    expect(await image(new Request("https://www.rxfilm.app/api/v1/ai/images", { method: "POST" }))).toBe(denied);
  });
});
