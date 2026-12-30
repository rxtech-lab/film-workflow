import "server-only";

import type { PublicationMetricRow, PublicationReportRow, PublicationRow, SocialAccountRow } from "@/lib/db/schema";
import type { Locale } from "@/lib/i18n/locale";
import { t, type MessageKey } from "@/lib/i18n/messages";
import { objectDownloadURL } from "@/lib/storage/s3";

/** What the app is sent. Nothing sealed, and no storage key, is ever listed here. */

export function wireAccount(row: SocialAccountRow) {
  return {
    id: row.id,
    platform: row.platform,
    remote_account_id: row.remoteAccountId,
    title: row.title,
    handle: row.handle,
    avatar_url: row.avatarUrl,
    status: row.status,
  };
}

export function wireMetric(row: PublicationMetricRow) {
  return {
    captured_at: row.capturedAt.toISOString(),
    views: row.views,
    likes: row.likes,
    comments: row.comments,
    shares: row.shares,
    subscribers_gained: row.subscribersGained,
    watch_minutes: row.watchMinutes,
    average_view_seconds: row.averageViewSeconds,
    average_view_percent: row.averageViewPercent,
  };
}

export function wireReport(row: PublicationReportRow) {
  return {
    scope: row.scope,
    publication_id: row.publicationId,
    content: row.content,
    revision: row.revision,
    model: row.model,
    metrics_through: row.metricsThrough?.toISOString() ?? null,
    created_at: row.createdAt.toISOString(),
    updated_at: row.updatedAt.toISOString(),
  };
}

/** Sending is the first nine tenths; what is left is the platform's own processing. */
function progress(row: PublicationRow) {
  if (row.status === "published") return 100;
  if (row.status === "processing") return 95;
  return row.videoSizeBytes ? Math.floor(Math.min(1, row.uploadedBytes / row.videoSizeBytes) * 90) : 0;
}

export async function wirePublication(row: PublicationRow, locale: Locale, latest?: PublicationMetricRow | null, report?: PublicationReportRow | null) {
  const fields = row.fields as { visibility?: string; description?: string; tags?: string[] };
  return {
    id: row.id,
    platform: row.platform,
    remote_account_id: row.remoteAccountId,
    account_title: row.accountTitle,
    status: row.status,
    progress_percent: progress(row),
    title: row.title,
    description: fields.description ?? "",
    tags: fields.tags ?? [],
    visibility: fields.visibility ?? null,
    remote_visibility: row.remoteVisibility,
    language: row.language,
    film_id: row.filmId,
    film_title: row.filmTitle,
    sequence_id: row.sequenceId,
    sequence_name: row.sequenceName,
    duration_seconds: row.durationSeconds,
    thumbnail_url: row.thumbnailKey
      ? await objectDownloadURL(row.thumbnailKey).catch(() => null)
      : row.remoteId ? `https://i.ytimg.com/vi/${row.remoteId}/hqdefault.jpg` : null,
    remote_id: row.remoteId,
    remote_url: row.remoteUrl,
    can_retry: row.status === "failed" && !row.remoteId && Boolean(row.videoKey) && row.errorCode !== "videoMissing",
    error: row.status === "failed" ? {
      code: row.errorCode ?? "requestFailed",
      message: t(locale, `error.social.${row.errorCode ?? "requestFailed"}` as MessageKey),
      detail: row.errorMessage,
    } : null,
    warning: row.warningCode ? t(locale, `warning.social.${row.warningCode}` as MessageKey) : null,
    created_at: row.createdAt.toISOString(),
    published_at: row.publishedAt?.toISOString() ?? null,
    last_synced_at: row.lastSyncedAt?.toISOString() ?? null,
    metrics: latest ? wireMetric(latest) : null,
    report_updated_at: report?.updatedAt.toISOString() ?? null,
    /** The numbers have moved on since the report was written. */
    report_outdated: Boolean(report && latest && (!report.metricsThrough || report.metricsThrough < latest.capturedAt)),
  };
}
