import { z } from "zod";
import { localizedNoStoreHeaders } from "@/lib/ai/http";
import { requireApiUser } from "@/lib/auth/bearer";
import { t } from "@/lib/i18n/messages";
import { requestLocale } from "@/lib/i18n/request";
import { parsePublishFields, publishForm } from "@/lib/social/form-schema";
import { badRequest, jsonBody, socialRouteError } from "@/lib/social/http";
import { getAccount, insertPublication, latestMetrics, listPublications, listReports } from "@/lib/social/repository";
import { wirePublication } from "@/lib/social/wire";
import { createPresignedUpload, PUBLISH_THUMBNAIL_MAX_BYTES, PUBLISH_VIDEO_MAX_BYTES, publishObjectKey } from "@/lib/storage/s3";

/** Everything the caller has published, newest first, with each video's latest numbers. */
export async function GET(request: Request) {
  try {
    const user = await requireApiUser(request);
    const locale = await requestLocale(request);
    const [rows, reports] = await Promise.all([listPublications(user.id), listReports(user.id)]);
    const metrics = await latestMetrics(rows.map((row) => row.id));
    const byVideo = new Map(reports.map((report) => [report.subject, report]));
    return Response.json({
      publications: await Promise.all(rows.map((row) => wirePublication(row, locale, metrics.get(row.id), byVideo.get(row.id)))),
    }, { headers: localizedNoStoreHeaders(locale) });
  } catch (cause) {
    return socialRouteError(cause);
  }
}

const optionalText = (max: number) => z.string().trim().max(max).nullish();
const input = z.object({
  account_id: z.string().min(1),
  fields: z.record(z.string(), z.unknown()),
  language: optionalText(40),
  film_id: optionalText(200),
  film_title: optionalText(300),
  sequence_id: optionalText(200),
  sequence_name: optionalText(300),
  outline: optionalText(40_000),
  duration_seconds: z.number().positive().max(12 * 60 * 60),
  video: z.object({ content_type: z.enum(["video/mp4", "video/quicktime"]), size_bytes: z.number().int().positive() }),
  thumbnail: z.object({ content_type: z.enum(["image/jpeg", "image/png"]), size_bytes: z.number().int().positive().max(PUBLISH_THUMBNAIL_MAX_BYTES) }).nullish(),
});

/**
 * Checks the details and hands back presigned uploads for the files. Nothing
 * reaches the platform until `/start` is called after they have arrived.
 */
export async function POST(request: Request) {
  try {
    const user = await requireApiUser(request);
    const locale = await requestLocale(request);
    const parsed = input.safeParse(await jsonBody(request));
    if (!parsed.success) return badRequest(locale, `${parsed.error.issues[0]?.path.join(".")}: ${parsed.error.issues[0]?.message}`);
    const data = parsed.data;
    const account = await getAccount(user.id, data.account_id);
    if (!account) throw new Error("NOT_FOUND");
    if (account.status !== "active") throw new Error("SOCIAL_RECONNECT");
    const checked = parsePublishFields(account.platform, data.fields, locale);
    if (!checked.ok) {
      // The sentence names the fields itself, for a client that only shows `error`.
      const titles = publishForm(account.platform, locale).properties;
      const details = Object.entries(checked.errors).map(([field, message]) => `${titles[field]?.title ?? field}: ${message}`);
      return Response.json({ code: "invalid_fields", error: [t(locale, "error.social.invalidFields"), ...details].join("\n"), fields: checked.errors }, { status: 422, headers: localizedNoStoreHeaders(locale) });
    }

    const id = crypto.randomUUID();
    const videoKey = publishObjectKey(user.id, id, "video", data.video.content_type === "video/mp4" ? "mp4" : "mov");
    const thumbnailKey = data.thumbnail ? publishObjectKey(user.id, id, "thumbnail", data.thumbnail.content_type === "image/png" ? "png" : "jpg") : null;
    const [video, thumbnail] = await Promise.all([
      createPresignedUpload({ key: videoKey, contentType: data.video.content_type, sizeBytes: data.video.size_bytes, maxBytes: PUBLISH_VIDEO_MAX_BYTES }),
      data.thumbnail && thumbnailKey
        ? createPresignedUpload({ key: thumbnailKey, contentType: data.thumbnail.content_type, sizeBytes: data.thumbnail.size_bytes, maxBytes: PUBLISH_THUMBNAIL_MAX_BYTES })
        : null,
    ]);
    const now = new Date();
    const row = await insertPublication({
      id,
      userId: user.id,
      platform: account.platform,
      remoteAccountId: account.remoteAccountId,
      accountTitle: account.title,
      fields: checked.fields,
      title: checked.fields.title,
      language: data.language || null,
      filmId: data.film_id || null,
      filmTitle: data.film_title || null,
      sequenceId: data.sequence_id || null,
      sequenceName: data.sequence_name || null,
      outline: data.outline || null,
      durationSeconds: data.duration_seconds,
      videoKey,
      videoType: data.video.content_type,
      videoSizeBytes: data.video.size_bytes,
      thumbnailKey,
      thumbnailType: data.thumbnail?.content_type ?? null,
      createdAt: now,
      updatedAt: now,
    });
    const wire = (upload: Awaited<ReturnType<typeof createPresignedUpload>>) => ({ url: upload.uploadURL, headers: upload.headers, expires_at: upload.expiresAt.toISOString() });
    return Response.json({
      publication: await wirePublication(row, locale),
      uploads: { video: wire(video), thumbnail: thumbnail ? wire(thumbnail) : null },
    }, { status: 201, headers: localizedNoStoreHeaders(locale) });
  } catch (cause) {
    return socialRouteError(cause);
  }
}
