import "server-only";

import { and, count, countDistinct, desc, eq, gt, lt, sql } from "drizzle-orm";
import { db } from "@/lib/db";
import { liveAppAnswers, liveAppRows, liveApps, type LiveAppRow } from "@/lib/db/schema";
import { TABLE_PAGE_SIZE, type LiveCells, type LiveField, type Tally } from "./schema";

export async function insertApp(row: typeof liveApps.$inferInsert) {
  const [created] = await db.insert(liveApps).values(row).returning();
  return created;
}

export async function deleteExpiredApps(userId: string, now: Date) {
  await db.delete(liveApps).where(and(eq(liveApps.userId, userId), lt(liveApps.expiresAt, now)));
}

export async function countApps(userId: string): Promise<number> {
  const [row] = await db.select({ value: count() }).from(liveApps).where(eq(liveApps.userId, userId));
  return row?.value ?? 0;
}

export async function ownedApp(userId: string, id: string): Promise<LiveAppRow | null> {
  const [row] = await db.select().from(liveApps).where(and(eq(liveApps.id, id), eq(liveApps.userId, userId))).limit(1);
  return row ?? null;
}

export async function publicApp(code: string, now: Date): Promise<LiveAppRow | null> {
  const [row] = await db.select().from(liveApps).where(and(eq(liveApps.code, code), gt(liveApps.expiresAt, now))).limit(1);
  return row ?? null;
}

export async function updateStatus(userId: string, id: string, status: "open" | "closed", now: Date): Promise<LiveAppRow | null> {
  const [row] = await db.update(liveApps).set({ status, updatedAt: now })
    .where(and(eq(liveApps.id, id), eq(liveApps.userId, userId))).returning();
  return row ?? null;
}

export async function removeApp(userId: string, id: string): Promise<boolean> {
  const rows = await db.delete(liveApps).where(and(eq(liveApps.id, id), eq(liveApps.userId, userId))).returning({ id: liveApps.id });
  return rows.length > 0;
}

export async function clearAnswers(appId: string) {
  await db.batch([
    db.delete(liveAppAnswers).where(eq(liveAppAnswers.appId, appId)),
    db.delete(liveAppRows).where(eq(liveAppRows.appId, appId)),
  ]);
}

/** Check open/expiry again in the write. Only the app-scoped cookie selects a row. */
export async function writeRow(appId: string, voter: string, cells: LiveCells | null, score: number) {
  const allowed = sql`${liveApps.id} = ${appId} and ${liveApps.status} = 'open'
    and ${liveApps.expiresAt} > now() and ${liveApps.table} is not null`;
  if (!cells) {
    // Removing an already absent entry succeeds as long as the app is open.
    const result = await db.execute(sql`
      with active as (select id from ${liveApps} where ${allowed} for share),
      removed as (delete from ${liveAppRows} where app_id in (select id from active) and voter = ${voter})
      select id from active`);
    return result.rows.length === 1;
  }
  const result = await db.execute(sql`
    insert into ${liveAppRows} (app_id, voter, cells, score, updated_at)
    select id, ${voter}, ${JSON.stringify(cells)}::jsonb, ${score}::double precision, now()
    from ${liveApps} where ${allowed} for share
    on conflict (app_id, voter) do update set cells = excluded.cells, score = excluded.score, updated_at = excluded.updated_at
    returning app_id`);
  return result.rows.length === 1;
}

export async function ownCells(appId: string, voter: string) {
  const [row] = await db.select({ cells: liveAppRows.cells }).from(liveAppRows)
    .where(and(eq(liveAppRows.appId, appId), eq(liveAppRows.voter, voter)));
  return row?.cells ?? null;
}

export async function countRows(appId: string) {
  const [row] = await db.select({ total: count() }).from(liveAppRows).where(eq(liveAppRows.appId, appId));
  return row.total;
}

/** Return cells only. Public callers must additionally project away all free text. */
export async function tableRows(appId: string, offset = 0) {
  const rows = await db.select({ cells: liveAppRows.cells }).from(liveAppRows)
    .where(eq(liveAppRows.appId, appId))
    .orderBy(desc(liveAppRows.score), desc(liveAppRows.updatedAt), liveAppRows.voter)
    .limit(TABLE_PAGE_SIZE).offset(offset);
  return rows.map(row => row.cells);
}

export async function participants(appId: string) {
  const result = await db.execute(sql`
    select count(*)::int as total from (
      select voter from ${liveAppRows} where app_id = ${appId}
      union select voter from ${liveAppAnswers} where app_id = ${appId}
    ) as participants`);
  return Number(result.rows[0].total);
}

/** Writes nothing if the app was closed after the page loaded. */
export async function saveAnswers(appId: string, voter: string, answers: Map<string, string>, now: Date): Promise<boolean> {
  const values = sql.join([...answers].map(([field, value]) => sql`(${field}::text, ${value}::text)`), sql`, `);
  const result = await db.execute(sql`
    insert into ${liveAppAnswers} (app_id, voter, field_id, value, updated_at)
    select ${liveApps.id}, ${voter}, answer.field_id, answer.value, ${now.toISOString()}::timestamptz
    from ${liveApps} cross join (values ${values}) as answer(field_id, value)
    where ${liveApps.id} = ${appId} and ${liveApps.status} = 'open'
    on conflict (app_id, voter, field_id) do update set value = excluded.value, updated_at = excluded.updated_at
    returning field_id`);
  return result.rows.length === answers.size;
}

export async function countAnswers(appId: string): Promise<number> {
  const [row] = await db.select({ value: count() }).from(liveAppAnswers).where(eq(liveAppAnswers.appId, appId));
  return row?.value ?? 0;
}

export async function voterAnswers(appId: string, voter: string): Promise<Record<string, string>> {
  const rows = await db.select({ fieldId: liveAppAnswers.fieldId, value: liveAppAnswers.value }).from(liveAppAnswers)
    .where(and(eq(liveAppAnswers.appId, appId), eq(liveAppAnswers.voter, voter)));
  return Object.fromEntries(rows.map(row => [row.fieldId, row.value]));
}

/** Messages are counted, never grouped: each one is different and none is public. */
export async function tally(appId: string, fields: LiveField[]): Promise<{ tallies: Tally[]; voters: number }> {
  const texts = fields.filter(field => field.kind === "text").map(field => field.id);
  const value = texts.length === 0 ? sql<string>`${liveAppAnswers.value}`
    : sql<string>`case when ${liveAppAnswers.fieldId} in (${sql.join(texts.map(id => sql`${id}`), sql`, `)}) then '' else ${liveAppAnswers.value} end`;
  const [tallies, voters] = await Promise.all([
    db.select({ fieldId: liveAppAnswers.fieldId, value, count: count() }).from(liveAppAnswers)
      .where(eq(liveAppAnswers.appId, appId)).groupBy(sql`1`, sql`2`),
    db.select({ value: countDistinct(liveAppAnswers.voter) }).from(liveAppAnswers).where(eq(liveAppAnswers.appId, appId)),
  ]);
  return { tallies, voters: voters[0]?.value ?? 0 };
}

export async function recentMessages(appId: string, fields: LiveField[], limit = 100) {
  const texts = fields.filter(field => field.kind === "text").map(field => field.id);
  if (texts.length === 0) return [];
  return db.select({ fieldId: liveAppAnswers.fieldId, text: liveAppAnswers.value, at: liveAppAnswers.updatedAt }).from(liveAppAnswers)
    .where(and(eq(liveAppAnswers.appId, appId), sql`${liveAppAnswers.fieldId} in (${sql.join(texts.map(id => sql`${id}`), sql`, `)})`))
    .orderBy(desc(liveAppAnswers.updatedAt)).limit(limit);
}
