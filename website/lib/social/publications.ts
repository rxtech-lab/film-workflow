import "server-only";

import type { PublicationRow } from "@/lib/db/schema";
import { deleteObject, getObjectBytes, getObjectRange, objectSize, PUBLISH_THUMBNAIL_MAX_BYTES } from "@/lib/storage/s3";
import { accessTokenFor } from "./accounts";
import { seal, unseal } from "./crypto";
import type { YouTubeFields } from "./form-schema";
import * as repository from "./repository";
import * as youtube from "./youtube";

/**
 * Moving a video from our storage to the platform.
 *
 * The app uploads to storage and asks for the publish to start. From there each
 * run moves as many chunks as fit in one function's lifetime and writes down
 * how far it got; the next poll from the app, or the hourly job when the app is
 * closed, carries on from that point.
 */

/** Google wants multiples of 256 KiB. */
const CHUNK_BYTES = 16 * 1024 * 1024;
/** Long enough for one chunk to be read, sent and written down. */
const LOCK_MS = 200_000;
/** Stop starting chunks here, inside the routes' 300-second limit. */
const RUN_MS = 150_000;
const MAX_ATTEMPTS = 8;
const PROCESSING_CHECK_MS = 10_000;
const FIRST_SYNC_MS = 60 * 60_000;

function uploadContext(id: string) {
  return `upload:${id}`;
}

function videoResource(row: PublicationRow): youtube.VideoResource {
  const fields = row.fields as YouTubeFields;
  return {
    snippet: {
      title: fields.title,
      description: fields.description,
      tags: fields.tags,
      categoryId: fields.category,
      ...(row.language && /^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$/.test(row.language) ? { defaultLanguage: row.language } : {}),
    },
    status: {
      privacyStatus: fields.visibility,
      selfDeclaredMadeForKids: fields.made_for_kids,
      containsSyntheticMedia: fields.synthetic_media,
    },
  };
}

/** The code the app shows a sentence for, from whatever stopped the publish. */
export function failureCode(cause: unknown) {
  if (cause instanceof youtube.YouTubeError) {
    if (["quotaExceeded", "dailyLimitExceeded"].includes(cause.reason)) return "quota";
    if (cause.reason === "uploadLimitExceeded") return "uploadLimit";
    if (cause.reason === "youtubeSignupRequired") return "noChannel";
    if (cause.status === 401) return "reconnect";
    return "rejected";
  }
  const message = cause instanceof Error ? cause.message : "";
  if (message === "SOCIAL_RECONNECT") return "reconnect";
  if (message === "SOCIAL_VIDEO_MISSING") return "videoMissing";
  return "requestFailed";
}

function isTransient(cause: unknown) {
  if (cause instanceof youtube.YouTubeError) return cause.transient;
  const message = cause instanceof Error ? cause.message : "";
  return !message.startsWith("SOCIAL_");
}

async function fail(row: PublicationRow, cause: unknown) {
  const code = failureCode(cause);
  console.error("Publishing failed", { publicationId: row.id, code, reason: cause instanceof Error ? cause.message : "unknown" });
  await repository.updatePublication(row.id, {
    status: "failed",
    errorCode: code,
    errorMessage: cause instanceof youtube.YouTubeError ? cause.detail || null : null,
  });
}

/** Starts, or starts again, sending a video that is waiting in storage. */
export async function beginTransfer(row: PublicationRow) {
  if (row.status !== "awaiting_upload" && row.status !== "failed") return row;
  // It reached the platform and failed there; sending the same file again would only repeat that.
  if (row.remoteId || !row.videoKey || await objectSize(row.videoKey) !== row.videoSizeBytes) throw new Error("SOCIAL_VIDEO_MISSING");
  return await repository.markTransferring(row.id) ?? await repository.getPublication(row.userId, row.id) ?? row;
}

async function send(row: PublicationRow, accessToken: string): Promise<string | null> {
  if (!row.videoKey) throw new Error("SOCIAL_VIDEO_MISSING");
  const context = uploadContext(row.id);
  const total = row.videoSizeBytes;
  const deadline = Date.now() + RUN_MS;
  let address = row.uploadUrlSealed ? unseal(row.uploadUrlSealed, context) : null;
  let offset = 0;

  if (address) {
    // Trust the platform's count over ours: the last run may have died after
    // sending a chunk, or after sending the whole video.
    const progress = await youtube.queryUpload(address, total);
    if (progress.state === "complete") return progress.videoId;
    if (progress.state === "expired") address = null;
    else offset = progress.received;
  }
  if (!address) {
    address = await youtube.startUpload(accessToken, videoResource(row), { type: row.videoType, sizeBytes: total });
    offset = 0;
    await repository.updatePublication(row.id, { uploadUrlSealed: seal(address, context), uploadedBytes: 0 });
  }

  while (offset < total) {
    if (Date.now() > deadline) return null;
    const chunk = await getObjectRange(row.videoKey, offset, Math.min(offset + CHUNK_BYTES, total) - 1);
    const progress = await youtube.uploadChunk(address, chunk, offset, total);
    if (progress.state === "complete") return progress.videoId;
    if (progress.state === "expired") {
      await repository.updatePublication(row.id, { uploadUrlSealed: null, uploadedBytes: 0 });
      throw new youtube.YouTubeError(503, "uploadSessionExpired", "");
    }
    if (progress.received <= offset) throw new youtube.YouTubeError(503, "uploadStalled", "");
    offset = progress.received;
    await repository.updatePublication(row.id, { uploadedBytes: offset, attempts: 0, lockedUntil: new Date(Date.now() + LOCK_MS) });
  }
  // Every byte is there but the answer with the id has not come; the next run asks for it.
  return null;
}

/** The video is on the platform. Record that before anything else can go wrong. */
async function arrived(row: PublicationRow, videoId: string, accessToken: string) {
  const now = new Date();
  await repository.updatePublication(row.id, {
    status: "processing",
    remoteId: videoId,
    remoteUrl: `https://www.youtube.com/watch?v=${videoId}`,
    uploadedBytes: row.videoSizeBytes,
    uploadUrlSealed: null,
    publishedAt: now,
    nextSyncAt: new Date(now.getTime() + FIRST_SYNC_MS),
  });
  if (row.thumbnailKey) {
    try {
      const image = await getObjectBytes(row.thumbnailKey, PUBLISH_THUMBNAIL_MAX_BYTES);
      await youtube.setThumbnail(accessToken, videoId, new Uint8Array(image.bytes), row.thumbnailType ?? "image/jpeg");
    } catch (cause) {
      console.error("Thumbnail was not accepted", { publicationId: row.id, reason: cause instanceof Error ? cause.message : "unknown" });
      await repository.updatePublication(row.id, { warningCode: "thumbnail" });
    }
  }
  await forgetVideo(row);
}

/** The platform has its own copy; ours has done its job. */
async function forgetVideo(row: PublicationRow) {
  if (!row.videoKey) return;
  try {
    await deleteObject(row.videoKey);
    await repository.updatePublication(row.id, { videoKey: null });
  } catch (cause) {
    console.error("Published video was not removed from storage", { publicationId: row.id, reason: cause instanceof Error ? cause.message : "unknown" });
  }
}

/** `uploaded` means YouTube is still working on it; anything else is an outcome. */
async function checkProcessing(row: PublicationRow, accessToken: string) {
  const state = await youtube.videoState(accessToken, row.remoteId!);
  if (!state) {
    // A brand-new id can take a moment to become readable.
    const age = Date.now() - (row.publishedAt?.getTime() ?? 0);
    if (age > 15 * 60_000) await repository.updatePublication(row.id, { status: "removed", nextSyncAt: null });
    return;
  }
  if (state.uploadStatus === "processed") {
    await repository.updatePublication(row.id, { status: "published", remoteVisibility: state.visibility });
  } else if (["failed", "rejected", "deleted"].includes(state.uploadStatus)) {
    await repository.updatePublication(row.id, { status: "failed", errorCode: "processing", errorMessage: state.reason, nextSyncAt: null });
  } else if (state.visibility !== row.remoteVisibility) {
    await repository.updatePublication(row.id, { remoteVisibility: state.visibility });
  }
}

export function needsAdvancing(row: PublicationRow) {
  return (row.status === "transferring" || row.status === "processing") && (!row.lockedUntil || row.lockedUntil.getTime() < Date.now());
}

/** One step forward for a publish in progress. Safe to call as often as anybody likes. */
export async function advancePublication(id: string) {
  const row = await repository.lockPublication(id, new Date(Date.now() + LOCK_MS));
  if (!row) return;
  // When the next step may start. Polls come every few seconds; an outage needs longer.
  let resumeAt: Date | null = null;
  try {
    const account = await repository.accountForPublication(row);
    if (!account) throw new Error("SOCIAL_RECONNECT");
    const accessToken = await accessTokenFor(account);
    if (row.status === "processing") {
      resumeAt = new Date(Date.now() + PROCESSING_CHECK_MS);
      await checkProcessing(row, accessToken);
    } else {
      const videoId = await send(row, accessToken);
      if (videoId) await arrived(row, videoId, accessToken);
    }
  } catch (cause) {
    // Once the video has an id the publish itself worked. A failed status check
    // is only a check that has to be repeated.
    if (row.status === "processing") {
      console.error("Processing check failed", { publicationId: row.id, reason: cause instanceof Error ? cause.message : "unknown" });
    } else if (isTransient(cause) && row.attempts + 1 < MAX_ATTEMPTS) {
      console.error("Publishing will be retried", { publicationId: row.id, attempt: row.attempts + 1, reason: cause instanceof Error ? cause.message : "unknown" });
      resumeAt = new Date(Date.now() + 5_000 * 2 ** row.attempts);
      await repository.updatePublication(row.id, { attempts: row.attempts + 1 });
    } else {
      await fail(row, cause);
    }
  } finally {
    await repository.updatePublication(row.id, { lockedUntil: resumeAt });
  }
}

/** Takes a publication off the list. The video on the platform is left alone. */
export async function forgetPublication(userId: string, id: string) {
  const row = await repository.getPublication(userId, id);
  if (!row) throw new Error("NOT_FOUND");
  if (row.status === "transferring" && row.lockedUntil && row.lockedUntil.getTime() > Date.now()) throw new Error("SOCIAL_BUSY");
  await repository.deletePublication(userId, id);
  for (const key of [row.videoKey, row.thumbnailKey]) if (key) await deleteObject(key).catch(() => undefined);
}

export async function clearAbandoned(before: Date) {
  for (const row of await repository.abandonedPublications(before, 25)) {
    if (row.status === "awaiting_upload") await repository.updatePublication(row.id, { status: "failed", errorCode: "videoMissing" });
    await forgetVideo(row);
  }
}
