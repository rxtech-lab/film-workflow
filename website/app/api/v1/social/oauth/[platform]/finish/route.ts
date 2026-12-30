import { z } from "zod";
import { noStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { requestLocale } from "@/lib/i18n/request";
import { finishSignIn } from "@/lib/social/accounts";
import { badRequest, jsonBody, socialRouteError } from "@/lib/social/http";
import { isSocialPlatform } from "@/lib/social/platforms";
import { wireAccount } from "@/lib/social/wire";

const body = z.object({ state: z.string().min(1).max(200), ticket: z.string().min(1).max(200) });

/** Trades the ticket the callback handed back for a connected channel. */
export async function POST(request: Request, { params }: { params: Promise<{ platform: string }> }) {
  try {
    const user = await requireApiUser(request);
    const { platform } = await params;
    if (!isSocialPlatform(platform)) throw new Error("NOT_FOUND");
    const parsed = body.safeParse(await jsonBody(request));
    if (!parsed.success) return badRequest(await requestLocale(request), parsed.error.issues[0]?.message);
    const account = await finishSignIn(user.id, platform, parsed.data.state, parsed.data.ticket);
    return Response.json({ account: wireAccount(account) }, { headers: noStoreHeaders() });
  } catch (cause) {
    return socialRouteError(cause);
  }
}
