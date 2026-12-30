import "server-only";

import type { PublicationMetricRow, PublicationRow } from "@/lib/db/schema";
import { accessTokenFor } from "./accounts";
import * as repository from "./repository";
import * as youtube from "./youtube";

const HOUR = 60 * 60_000;
const DAY = 24 * HOUR;
/** An unchanged reading is still written down this often, so a chart shows a flat line rather than a gap. */
const HEARTBEAT_MS = 6 * HOUR;
/** Asking again sooner than this returns the same numbers and spends API quota. */
export const MANUAL_SYNC_INTERVAL_MS = 60_000;

/** Views move fastest at first, so that is when they are read most often. */
export function nextSync(publishedAt: Date, now: Date) {
  const age = now.getTime() - publishedAt.getTime();
  const wait = age < 3 * DAY ? HOUR : age < 14 * DAY ? 3 * HOUR : age < 60 * DAY ? 12 * HOUR : DAY;
  return new Date(now.getTime() + wait);
}

const numbers = ["views", "likes", "comments", "shares", "subscribersGained", "watchMinutes", "averageViewSeconds", "averageViewPercent"] as const;

export function metricsChanged(previous: PublicationMetricRow | undefined, next: Pick<PublicationMetricRow, (typeof numbers)[number]>) {
  return !previous || numbers.some((name) => previous[name] !== next[name]);
}

export async function syncPublication(row: PublicationRow) {
  if (row.status !== "published" || !row.remoteId || !row.publishedAt) return;
  const now = new Date();
  // Claim the slot first: a slow run then never overlaps with the next one.
  await repository.updatePublication(row.id, { nextSyncAt: nextSync(row.publishedAt, now) });
  const account = await repository.accountForPublication(row);
  if (!account) return;
  const accessToken = await accessTokenFor(account);
  const state = await youtube.videoState(accessToken, row.remoteId);
  if (!state) {
    await repository.updatePublication(row.id, { status: "removed", nextSyncAt: null, lastSyncedAt: now });
    return;
  }
  const detail = await youtube.videoAnalytics(accessToken, row.remoteId, row.publishedAt);
  const previous = (await repository.latestMetrics([row.id])).get(row.id);
  // An analytics query that failed or is not ready keeps the last known value;
  // writing null would read as the number having gone away.
  const reading = {
    views: state.views,
    likes: state.likes,
    comments: state.comments,
    shares: detail.shares ?? previous?.shares ?? null,
    subscribersGained: detail.subscribersGained ?? previous?.subscribersGained ?? null,
    watchMinutes: detail.watchMinutes ?? previous?.watchMinutes ?? null,
    averageViewSeconds: detail.averageViewSeconds ?? previous?.averageViewSeconds ?? null,
    averageViewPercent: detail.averageViewPercent ?? previous?.averageViewPercent ?? null,
  };
  if (metricsChanged(previous, reading) || now.getTime() - previous!.capturedAt.getTime() >= HEARTBEAT_MS) {
    await repository.insertMetric({ id: crypto.randomUUID(), publicationId: row.id, capturedAt: now, ...reading });
  }
  await repository.updatePublication(row.id, {
    remoteVisibility: state.visibility,
    lastSyncedAt: now,
    insights: {
      retention: detail.retention?.length ? detail.retention : row.insights.retention,
      traffic: detail.traffic?.length ? detail.traffic : row.insights.traffic,
    },
  });
}

/** Runs through `rows` a few at a time. One video's failure does not stop the others. */
export async function syncAll(rows: PublicationRow[], deadline = Number.POSITIVE_INFINITY) {
  const queue = [...rows];
  let failed = 0;
  let reconnect = false;
  await Promise.all(Array.from({ length: 4 }, async () => {
    for (let row = queue.shift(); row && Date.now() < deadline; row = queue.shift()) {
      try {
        await syncPublication(row);
      } catch (cause) {
        failed += 1;
        const message = cause instanceof Error ? cause.message : "unknown";
        reconnect ||= message === "SOCIAL_RECONNECT";
        console.error("Analytics sync failed", { publicationId: row.id, reason: message });
      }
    }
  }));
  return { failed, reconnect };
}
