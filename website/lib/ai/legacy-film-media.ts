import { flowcyMedia } from "./flowcy-media";
import { aiRouteError } from "./http";

/** Older Film clients require a usage field to decode successful media responses. */
export async function legacyFilmMedia(request: Request, path: "/api/v1/ai/images" | "/api/v1/ai/speech") {
  try {
    const response = await flowcyMedia(request, path);
    if (!response.ok || !response.body) return response;
    const prefix = new TextEncoder().encode('{"usage":{"chargedPoints":0,"availablePoints":0},');

    // Flowcy streams large JSON objects starting with "{" and containing the media.
    // Insert the legacy field without buffering the base64 image or audio.
    let started = false;
    const body = response.body.pipeThrough(new TransformStream<Uint8Array, Uint8Array>({
      transform(chunk, controller) {
        if (!chunk.length) return;
        if (!started) {
          if (chunk[0] !== 0x7b) throw new Error("Invalid Flowcy media response");
          controller.enqueue(prefix);
          chunk = chunk.subarray(1);
          started = true;
        }
        controller.enqueue(chunk);
      },
    }));
    const headers = new Headers(response.headers);
    headers.delete("content-length");
    return new Response(body, { status: response.status, headers });
  } catch (cause) {
    return aiRouteError(cause);
  }
}
