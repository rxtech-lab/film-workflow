import { flowcyMedia } from "@/lib/ai/flowcy-media";
import { aiRouteError } from "@/lib/ai/http";

export async function POST(request: Request) {
  try {
    return await flowcyMedia(request, "/api/v1/uploads");
  } catch (cause) {
    return aiRouteError(cause);
  }
}
