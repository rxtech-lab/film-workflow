import "server-only";

import { and, asc, desc, eq, inArray, isNotNull, isNull, lt, lte, or, sql } from "drizzle-orm";
import { db } from "@/lib/db";
import {
  publicationMetrics,
  publicationReports,
  publications,
  socialAccounts,
  socialOauthSessions,
  type PublicationMetricRow,
  type PublicationReportRow,
  type PublicationRow,
  type SocialAccountRow,
} from "@/lib/db/schema";
import type { SocialPlatform } from "./platforms";

/** Every query publishing makes. The rules live in the modules that call it. */

// MARK: - Sign-in sessions

export type OauthSessionRow = typeof socialOauthSessions.$inferSelect;

export async function insertOauthSession(row: typeof socialOauthSessions.$inferInsert) {
  await db.delete(socialOauthSessions).where(lt(socialOauthSessions.expiresAt, new Date()));
  await db.insert(socialOauthSessions).values(row);
}

/** Parks the code once. A replayed callback finds the ticket already set and changes nothing. */
export async function parkOauthCode(stateHash: string, platform: SocialPlatform, codeSealed: string, ticketHash: string) {
  const rows = await db.update(socialOauthSessions)
    .set({ codeSealed, ticketHash })
    .where(and(
      eq(socialOauthSessions.stateHash, stateHash),
      eq(socialOauthSessions.platform, platform),
      isNull(socialOauthSessions.ticketHash),
      sql`${socialOauthSessions.expiresAt} > now()`,
    ))
    .returning({ stateHash: socialOauthSessions.stateHash });
  return rows.length > 0;
}

/** Hands the session over once, to the person who started it and holds the ticket. */
export async function takeOauthSession(input: { stateHash: string; ticketHash: string; userId: string; platform: SocialPlatform }) {
  const rows = await db.delete(socialOauthSessions)
    .where(and(
      eq(socialOauthSessions.stateHash, input.stateHash),
      eq(socialOauthSessions.ticketHash, input.ticketHash),
      eq(socialOauthSessions.userId, input.userId),
      eq(socialOauthSessions.platform, input.platform),
      sql`${socialOauthSessions.expiresAt} > now()`,
    ))
    .returning();
  return rows[0] ?? null;
}

// MARK: - Accounts

export async function upsertAccount(row: typeof socialAccounts.$inferInsert) {
  const rows = await db.insert(socialAccounts).values(row).onConflictDoUpdate({
    target: [socialAccounts.userId, socialAccounts.platform, socialAccounts.remoteAccountId],
    set: {
      title: row.title,
      handle: row.handle,
      avatarUrl: row.avatarUrl,
      scopes: row.scopes,
      accessTokenSealed: row.accessTokenSealed,
      refreshTokenSealed: row.refreshTokenSealed,
      accessTokenExpiresAt: row.accessTokenExpiresAt,
      status: row.status,
      updatedAt: row.updatedAt,
    },
  }).returning();
  return rows[0];
}

export function listAccounts(userId: string) {
  return db.select().from(socialAccounts).where(eq(socialAccounts.userId, userId)).orderBy(asc(socialAccounts.createdAt));
}

export async function getAccount(userId: string, id: string): Promise<SocialAccountRow | null> {
  return (await db.select().from(socialAccounts).where(and(eq(socialAccounts.id, id), eq(socialAccounts.userId, userId))).limit(1))[0] ?? null;
}

export async function accountForPublication(row: Pick<PublicationRow, "userId" | "platform" | "remoteAccountId">): Promise<SocialAccountRow | null> {
  return (await db.select().from(socialAccounts).where(and(
    eq(socialAccounts.userId, row.userId),
    eq(socialAccounts.platform, row.platform),
    eq(socialAccounts.remoteAccountId, row.remoteAccountId),
  )).limit(1))[0] ?? null;
}

export async function updateAccount(id: string, changes: Partial<typeof socialAccounts.$inferInsert>) {
  await db.update(socialAccounts).set({ ...changes, updatedAt: new Date() }).where(eq(socialAccounts.id, id));
}

export async function deleteAccount(userId: string, id: string) {
  return (await db.delete(socialAccounts).where(and(eq(socialAccounts.id, id), eq(socialAccounts.userId, userId))).returning())[0] ?? null;
}

// MARK: - Publications

export async function insertPublication(row: typeof publications.$inferInsert) {
  return (await db.insert(publications).values(row).returning())[0];
}

export async function getPublication(userId: string, id: string): Promise<PublicationRow | null> {
  return (await db.select().from(publications).where(and(eq(publications.id, id), eq(publications.userId, userId))).limit(1))[0] ?? null;
}

export function listPublications(userId: string, limit = 500) {
  return db.select().from(publications).where(eq(publications.userId, userId)).orderBy(desc(publications.createdAt)).limit(limit);
}

export async function updatePublication(id: string, changes: Partial<typeof publications.$inferInsert>) {
  return (await db.update(publications).set({ ...changes, updatedAt: new Date() }).where(eq(publications.id, id)).returning())[0] ?? null;
}

export async function deletePublication(userId: string, id: string) {
  return (await db.delete(publications).where(and(eq(publications.id, id), eq(publications.userId, userId))).returning())[0] ?? null;
}

/** Null when somebody else already started it, whose progress must not be reset. */
export async function markTransferring(id: string): Promise<PublicationRow | null> {
  return (await db.update(publications).set({
    status: "transferring", attempts: 0, errorCode: null, errorMessage: null, lockedUntil: null, updatedAt: new Date(),
  }).where(and(eq(publications.id, id), inArray(publications.status, ["awaiting_upload", "failed"]))).returning())[0] ?? null;
}

/** Only one worker sends a video at a time; the lock runs out if that worker dies. */
export async function lockPublication(id: string, until: Date): Promise<PublicationRow | null> {
  return (await db.update(publications).set({ lockedUntil: until, updatedAt: new Date() }).where(and(
    eq(publications.id, id),
    inArray(publications.status, ["transferring", "processing"]),
    or(isNull(publications.lockedUntil), lt(publications.lockedUntil, new Date())),
  )).returning())[0] ?? null;
}

export function publicationsToAdvance(limit: number) {
  return db.select().from(publications).where(and(
    inArray(publications.status, ["transferring", "processing"]),
    or(isNull(publications.lockedUntil), lt(publications.lockedUntil, new Date())),
  )).orderBy(asc(publications.updatedAt)).limit(limit);
}

export function publicationsToSync(limit: number) {
  return db.select().from(publications).where(and(
    eq(publications.status, "published"),
    isNotNull(publications.nextSyncAt),
    lte(publications.nextSyncAt, new Date()),
  )).orderBy(asc(publications.nextSyncAt)).limit(limit);
}

/** Videos still in our storage that nobody finished sending. */
export function abandonedPublications(before: Date, limit: number) {
  return db.select().from(publications).where(and(
    inArray(publications.status, ["awaiting_upload", "failed"]),
    isNotNull(publications.videoKey),
    lt(publications.updatedAt, before),
  )).limit(limit);
}

// MARK: - Metrics

export async function insertMetric(row: typeof publicationMetrics.$inferInsert) {
  await db.insert(publicationMetrics).values(row);
}

export function listMetrics(publicationId: string) {
  return db.select().from(publicationMetrics).where(eq(publicationMetrics.publicationId, publicationId)).orderBy(asc(publicationMetrics.capturedAt)).limit(5000);
}

export async function latestMetrics(publicationIds: string[]) {
  if (!publicationIds.length) return new Map<string, PublicationMetricRow>();
  const rows = await db.selectDistinctOn([publicationMetrics.publicationId]).from(publicationMetrics)
    .where(inArray(publicationMetrics.publicationId, publicationIds))
    .orderBy(publicationMetrics.publicationId, desc(publicationMetrics.capturedAt));
  return new Map(rows.map((row) => [row.publicationId, row]));
}

// MARK: - Reports

export function listReports(userId: string) {
  return db.select().from(publicationReports).where(eq(publicationReports.userId, userId));
}

export async function getReport(userId: string, subject: string): Promise<PublicationReportRow | null> {
  return (await db.select().from(publicationReports).where(and(eq(publicationReports.userId, userId), eq(publicationReports.subject, subject))).limit(1))[0] ?? null;
}

/** Writing a report again replaces it in place and counts the revision up. */
export async function upsertReport(row: typeof publicationReports.$inferInsert) {
  return (await db.insert(publicationReports).values(row).onConflictDoUpdate({
    target: [publicationReports.userId, publicationReports.subject],
    set: {
      content: row.content,
      model: row.model,
      metricsThrough: row.metricsThrough,
      updatedAt: row.updatedAt,
      revision: sql`${publicationReports.revision} + 1`,
    },
  }).returning())[0];
}
