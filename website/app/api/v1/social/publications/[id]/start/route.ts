import { after } from "next/server";
import { localizedNoStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { requestLocale } from "@/lib/i18n/request";
import { socialRouteError } from "@/lib/social/http";
import { advancePublication, beginTransfer, needsAdvancing } from "@/lib/social/publications";
import { getPublication } from "@/lib/social/repository";
import { wirePublication } from "@/lib/social/wire";

export const maxDuration = 300;

/** The files have arrived: start publishing, or try a failed publish again. */
export async function POST(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const user = await requireApiUser(request);
    const locale = await requestLocale(request);
    const row = await getPublication(user.id, (await params).id);
    if (!row) throw new Error("NOT_FOUND");
    const started = await beginTransfer(row);
    if (needsAdvancing(started)) after(() => advancePublication(started.id));
    return Response.json({ publication: await wirePublication(started, locale) }, { headers: localizedNoStoreHeaders(locale) });
  } catch (cause) {
    return socialRouteError(cause);
  }
}
