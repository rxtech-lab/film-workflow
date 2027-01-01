import { noStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { liveRouteError } from "@/lib/live/http";
import { countRows, ownedApp, tableRows } from "@/lib/live/repository";
import { MAX_ANSWERS_PER_APP } from "@/lib/live/schema";

/** The host can page through complete entries. Never return the browser cookie. */
export async function GET(request: Request, { params }: { params: Promise<{ id: string; offset: string }> }) {
  try {
    const user = await requireApiUser(request);
    const { id, offset } = await params;
    if (!/^\d{1,6}$/.test(offset) || Number(offset) >= MAX_ANSWERS_PER_APP) throw new Error("LIVE_INVALID");
    const app = await ownedApp(user.id, id);
    if (!app?.table || app.expiresAt <= new Date()) throw new Error("LIVE_NOT_FOUND");
    const [total, rows] = await Promise.all([countRows(id), tableRows(id, Number(offset))]);
    return Response.json({ total, rows }, { headers: noStoreHeaders() });
  } catch (cause) {
    return liveRouteError(cause, request);
  }
}
