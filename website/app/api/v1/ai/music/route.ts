import { flowcyMedia } from "@/lib/ai/flowcy-media";
import { aiRouteError } from "@/lib/ai/http";

export const maxDuration = 300;

export async function POST(request: Request) {
  try {
    // Released Film clients send inline reference images on this route.
    return await flowcyMedia(request, "/api/v1/ai/music", 4_500_000);
  } catch (cause) {
    return aiRouteError(cause);
  }
}
