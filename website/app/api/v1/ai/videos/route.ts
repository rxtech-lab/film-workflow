import { flowcyMedia } from "@/lib/ai/flowcy-media";
import { aiRouteError } from "@/lib/ai/http";

export const maxDuration = 300;

/** Compatibility endpoint for Film Studio versions that submit via the website. */
export async function POST(request: Request) {
  try {
    return await flowcyMedia(request, "/api/v1/ai/videos");
  } catch (cause) {
    return aiRouteError(cause);
  }
}
