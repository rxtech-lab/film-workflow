import { localizedNoStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { requestLocale } from "@/lib/i18n/request";
import { badRequest, jsonBody, socialRouteError } from "@/lib/social/http";
import { GENERAL_REPORT, reportInput } from "@/lib/social/reports";
import { listReports, upsertReport } from "@/lib/social/repository";
import { wireReport } from "@/lib/social/wire";

/** Every report the caller has: the general one, and each video's. */
export async function GET(request: Request) {
  try {
    const user = await requireApiUser(request);
    const reports = await listReports(user.id);
    const general = reports.find((report) => report.subject === GENERAL_REPORT);
    return Response.json({
      general: general ? wireReport(general) : null,
      videos: reports.filter((report) => report.scope === "video").map(wireReport),
    }, { headers: localizedNoStoreHeaders(await requestLocale(request)) });
  } catch (cause) {
    return socialRouteError(cause);
  }
}

/** Saves the general report across all published videos, replacing the one before it. */
export async function PUT(request: Request) {
  try {
    const user = await requireApiUser(request);
    const locale = await requestLocale(request);
    const parsed = reportInput.safeParse(await jsonBody(request));
    if (!parsed.success) return badRequest(locale, `${parsed.error.issues[0]?.path.join(".")}: ${parsed.error.issues[0]?.message}`);
    const now = new Date();
    const report = await upsertReport({
      id: crypto.randomUUID(),
      userId: user.id,
      scope: "general",
      subject: GENERAL_REPORT,
      publicationId: null,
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
