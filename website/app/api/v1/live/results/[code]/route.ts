import { appResults, findApp } from "@/lib/live/apps";
import { liveRouteError } from "@/lib/live/http";

/**
 * Polled by every open page and by the desk. The CDN answers most of it, so a
 * large audience costs about one query a second.
 */
export async function GET(request: Request, { params }: { params: Promise<{ code: string }> }) {
  try {
    const row = await findApp((await params).code);
    if (!row) throw new Error("LIVE_NOT_FOUND");
    return Response.json(await appResults(row), {
      headers: { "Cache-Control": "public, max-age=0, s-maxage=1, stale-while-revalidate=4" },
    });
  } catch (cause) {
    return liveRouteError(cause, request);
  }
}
