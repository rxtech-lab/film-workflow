import { localizedNoStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { requestLocale } from "@/lib/i18n/request";
import { badRequest, jsonBody, socialRouteError } from "@/lib/social/http";
import { reportInput } from "@/lib/social/reports";
import { getPublication, upsertReport } from "@/lib/social/repository";
import { wireReport } from "@/lib/social/wire";

/** Saves this video's report, replacing the one before it. */
export async function PUT(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const user = await requireApiUser(request);
    const locale = await requestLocale(request);
    const publication = await getPublication(user.id, (await params).id);
    if (!publication) throw new Error("NOT_FOUND");
    const parsed = reportInput.safeParse(await jsonBody(request));
    if (!parsed.success) return badRequest(locale, `${parsed.error.issues[0]?.path.join(".")}: ${parsed.error.issues[0]?.message}`);
    const now = new Date();
    const report = await upsertReport({
      id: crypto.randomUUID(),
      userId: user.id,
      scope: "video",
      subject: publication.id,
      publicationId: publication.id,
      content: parsed.data.content,
      model: parsed.data.model ?? null,
      metricsThrough: parsed.data.metrics_through ? new Date(parsed.data.metrics_through) : null,
      createdAt: now,
      updatedAt: now,
    });
    return Response.json({ report: wireReport(report) }, { headers: localizedNoStoreHeaders(locale) });
  } catch (cause) {
    return socialRouteError(cause);
  }
}
