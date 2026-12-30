import { noStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { disconnect } from "@/lib/social/accounts";
import { socialRouteError } from "@/lib/social/http";

/** Disconnects a channel and withdraws our access to it. Published videos and their history stay. */
export async function DELETE(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const user = await requireApiUser(request);
    await disconnect(user.id, (await params).id);
    return Response.json({ ok: true }, { headers: noStoreHeaders() });
  } catch (cause) {
    return socialRouteError(cause);
  }
}
