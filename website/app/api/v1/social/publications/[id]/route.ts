import { after } from "next/server";
import { localizedNoStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { requestLocale } from "@/lib/i18n/request";
import { socialRouteError } from "@/lib/social/http";
import { advancePublication, forgetPublication, needsAdvancing } from "@/lib/social/publications";
import { getPublication, getReport, listMetrics } from "@/lib/social/repository";
import { wireMetric, wirePublication, wireReport } from "@/lib/social/wire";

// A poll of an unfinished publish carries the transfer on in `after()`.
export const maxDuration = 300;

/** One video in full: status, every reading, retention, traffic and its report. */
export async function GET(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const user = await requireApiUser(request);
    const locale = await requestLocale(request);
    const row = await getPublication(user.id, (await params).id);
    if (!row) throw new Error("NOT_FOUND");
    if (needsAdvancing(row)) after(() => advancePublication(row.id));
    const [metrics, report] = await Promise.all([listMetrics(row.id), getReport(user.id, row.id)]);
    return Response.json({
      publication: await wirePublication(row, locale, metrics.at(-1), report),
      metrics: metrics.map(wireMetric),
      retention: row.insights.retention ?? [],
      traffic: row.insights.traffic ?? [],
      outline: row.outline,
      report: report ? wireReport(report) : null,
    }, { headers: localizedNoStoreHeaders(locale) });
  } catch (cause) {
    return socialRouteError(cause);
  }
}

/** Removes the video from Film Studio's list and history. It stays on the platform. */
export async function DELETE(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const user = await requireApiUser(request);
    await forgetPublication(user.id, (await params).id);
    return Response.json({ ok: true }, { headers: localizedNoStoreHeaders(await requestLocale(request)) });
  } catch (cause) {
    return socialRouteError(cause);
  }
}
