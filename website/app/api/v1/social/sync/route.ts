import { z } from "zod";
import { noStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { requestLocale } from "@/lib/i18n/request";
import { MANUAL_SYNC_INTERVAL_MS, syncAll } from "@/lib/social/analytics";
import { badRequest, jsonBody, socialRouteError } from "@/lib/social/http";
import { listPublications } from "@/lib/social/repository";

export const maxDuration = 300;

const body = z.object({ publication_id: z.string().max(200).nullish() });

/** Reads fresh numbers now, for one video or for the fifty newest. */
export async function POST(request: Request) {
  try {
    const user = await requireApiUser(request);
    const parsed = body.safeParse(await jsonBody(request) ?? {});
    if (!parsed.success) return badRequest(await requestLocale(request), parsed.error.issues[0]?.message);
    const rows = (await listPublications(user.id))
      .filter((row) => row.status === "published" && (!parsed.data.publication_id || row.id === parsed.data.publication_id))
      .filter((row) => !row.lastSyncedAt || Date.now() - row.lastSyncedAt.getTime() > MANUAL_SYNC_INTERVAL_MS)
      .slice(0, 50);
    const result = await syncAll(rows, Date.now() + 120_000);
    return Response.json({ synced: rows.length - result.failed, failed: result.failed, needs_reconnect: result.reconnect }, { headers: noStoreHeaders() });
  } catch (cause) {
    return socialRouteError(cause);
  }
}
