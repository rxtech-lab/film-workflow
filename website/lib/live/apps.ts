import "server-only";

import { randomInt, randomUUID } from "node:crypto";
import { getSiteUrl } from "@/app/lib/site";
import type { LiveAppRow } from "@/lib/db/schema";
import * as repository from "./repository";
import { APP_LIFETIME_DAYS, codePattern, MAX_ANSWERS_PER_APP, MAX_APPS_PER_USER, publicCells, readAnswers, readCells, summarize, type LiveDraft, type LiveResults } from "./schema";

// Without letters and digits that look alike, for anyone who types the address.
const alphabet = "abcdefghjkmnpqrstuvwxyz23456789";
const newCode = () => Array.from({ length: 8 }, () => alphabet[randomInt(alphabet.length)]).join("");

export const appUrl = (code: string) => `${getSiteUrl()}/live/${code}`;

export function wireApp(row: LiveAppRow) {
  return { id: row.id, code: row.code, url: appUrl(row.code), title: row.title, status: row.status, fields: row.fields, table: row.table ?? undefined };
}

export async function createApp(userId: string, draft: LiveDraft, now = new Date()) {
  await repository.deleteExpiredApps(userId, now);
  if (await repository.countApps(userId) >= MAX_APPS_PER_USER) throw new Error("LIVE_TOO_MANY");
  return repository.insertApp({
    id: randomUUID(), code: newCode(), userId, title: draft.title, fields: draft.fields, page: draft.page ?? null, table: draft.table ?? null,
    status: "open", createdAt: now, updatedAt: now, expiresAt: new Date(now.getTime() + APP_LIFETIME_DAYS * 86_400_000),
  });
}

export async function changeApp(userId: string, id: string, change: { status?: "open" | "closed"; reset?: true }) {
  let row = await repository.ownedApp(userId, id);
  if (!row) throw new Error("LIVE_NOT_FOUND");
  if (change.reset) await repository.clearAnswers(row.id);
  if (change.status) row = await repository.updateStatus(userId, id, change.status, new Date());
  if (!row) throw new Error("LIVE_NOT_FOUND");
  return row;
}

export async function findApp(code: string) {
  return codePattern.test(code) ? repository.publicApp(code, new Date()) : null;
}

export async function appResults(row: LiveAppRow): Promise<LiveResults> {
  const table = row.table;
  const [answers, total, cells, combined] = await Promise.all([
    row.fields.length ? repository.tally(row.id, row.fields) : { tallies: [], voters: 0 },
    table ? repository.countRows(row.id) : 0,
    table?.columns.some(c => c.kind !== "text") ? repository.tableRows(row.id) : [],
    table && row.fields.length ? repository.participants(row.id) : undefined,
  ]);
  const results = summarize({ title: row.title, fields: row.fields, open: row.status === "open", url: appUrl(row.code) },
    answers.tallies, combined ?? (table ? total : answers.voters));
  if (table) results.table = { total, rows: cells.map(entry => publicCells(table, entry)) };
  return results;
}

export async function changeRow(code: string, voter: string, input: unknown) {
  const app = await findApp(code);
  if (!app) throw new Error("LIVE_NOT_FOUND");
  if (app.status !== "open") throw new Error("LIVE_CLOSED");
  if (!app.table) throw new Error("LIVE_INVALID");
  const cells = readCells(app.table, input);
  if (input !== null && !cells) throw new Error("LIVE_INVALID");
  if (cells && await repository.countRows(app.id) >= MAX_ANSWERS_PER_APP && !await repository.ownCells(app.id, voter)) {
    throw new Error("LIVE_FULL");
  }
  const score = cells && app.table.rankBy ? Number(cells[app.table.rankBy]) : 0;
  if (!await repository.writeRow(app.id, voter, cells, score)) throw new Error("LIVE_CLOSED");
  return cells ? publicCells(app.table, cells) : null;
}

export async function answerApp(code: string, voter: string, input: unknown) {
  const row = await findApp(code);
  if (!row) throw new Error("LIVE_NOT_FOUND");
  if (row.status !== "open") throw new Error("LIVE_CLOSED");
  const answers = readAnswers(row.fields, input);
  if (!answers) throw new Error("LIVE_INVALID");
  if (await repository.countAnswers(row.id) >= MAX_ANSWERS_PER_APP) throw new Error("LIVE_FULL");
  if (!await repository.saveAnswers(row.id, voter, answers, new Date())) throw new Error("LIVE_CLOSED");
}
