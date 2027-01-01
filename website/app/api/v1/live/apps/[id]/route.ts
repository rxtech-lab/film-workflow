import { noStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { changeApp, wireApp } from "@/lib/live/apps";
import { liveRouteError } from "@/lib/live/http";
import { ownedApp, recentMessages, removeApp } from "@/lib/live/repository";
import { liveChangeSchema } from "@/lib/live/schema";

type Context = { params: Promise<{ id: string }> };

/** What people wrote. Only the owner can read it. */
export async function GET(request: Request, { params }: Context) {
  try {
    const user = await requireApiUser(request);
    const row = await ownedApp(user.id, (await params).id);
    if (!row) throw new Error("LIVE_NOT_FOUND");
    const messages = await recentMessages(row.id, row.fields);
    return Response.json({
      app: wireApp(row),
      messages: messages.map(message => ({ fieldId: message.fieldId, text: message.text, at: message.at.toISOString() })),
    }, { headers: noStoreHeaders() });
  } catch (cause) {
    return liveRouteError(cause, request);
  }
}

export async function PATCH(request: Request, { params }: Context) {
  try {
    const user = await requireApiUser(request);
    const change = liveChangeSchema.safeParse(await request.json().catch(() => null));
    if (!change.success) throw new Error("LIVE_INVALID");
    return Response.json({ app: wireApp(await changeApp(user.id, (await params).id, change.data)) }, { headers: noStoreHeaders() });
  } catch (cause) {
    return liveRouteError(cause, request);
  }
}

export async function DELETE(request: Request, { params }: Context) {
  try {
    const user = await requireApiUser(request);
    if (!await removeApp(user.id, (await params).id)) throw new Error("LIVE_NOT_FOUND");
    return Response.json({ ok: true }, { headers: noStoreHeaders() });
  } catch (cause) {
    return liveRouteError(cause, request);
  }
}
