import { noStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { createApp, wireApp } from "@/lib/live/apps";
import { liveRouteError } from "@/lib/live/http";
import { liveDraftSchema } from "@/lib/live/schema";

/** Hosts a vote or a designed page for the audience of a show. */
export async function POST(request: Request) {
  try {
    const user = await requireApiUser(request);
    const draft = liveDraftSchema.safeParse(await request.json().catch(() => null));
    if (!draft.success) throw new Error("LIVE_INVALID");
    return Response.json({ app: wireApp(await createApp(user.id, draft.data)) }, { status: 201, headers: noStoreHeaders() });
  } catch (cause) {
    return liveRouteError(cause, request);
  }
}
