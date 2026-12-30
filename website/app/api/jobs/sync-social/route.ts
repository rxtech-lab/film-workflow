import { handleSchedule } from "@vercel/schedules";
import { syncAll } from "@/lib/social/analytics";
import { advancePublication, clearAbandoned } from "@/lib/social/publications";
import { publicationsToAdvance, publicationsToSync } from "@/lib/social/repository";

/**
 * Hourly, from `vercel.json`. The function is private: only Vercel's scheduler
 * can call it. Each part picks up whatever is due, so a repeated or a missed
 * run does no harm.
 */
export const maxDuration = 300;

export const POST = handleSchedule(async () => {
  const started = Date.now();
  await clearAbandoned(new Date(started - 24 * 60 * 60_000));
  await syncAll(await publicationsToSync(200), started + 100_000);
  // Publishes whose app was closed halfway. Side by side, because one large
  // video can take a whole run.
  await Promise.all((await publicationsToAdvance(4)).map((row) => advancePublication(row.id)));
});
