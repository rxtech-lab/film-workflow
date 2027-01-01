"use server";

import { randomUUID } from "node:crypto";
import { cookies } from "next/headers";
import { t } from "@/lib/i18n/messages";
import { requestLocale } from "@/lib/i18n/request";
import { answerApp, changeRow, findApp } from "@/lib/live/apps";
import { liveFailure } from "@/lib/live/http";
import { ownCells } from "@/lib/live/repository";
import { APP_LIFETIME_DAYS, codePattern, publicCells, type LiveCells } from "@/lib/live/schema";
import { voterCookie, voterPattern } from "./voter";

/** Saves one browser's answers. The cookie is random and only identifies it within this page. */
export async function submitAnswers(code: string, answers: unknown): Promise<{ error?: string }> {
  return save(code, voter => answerApp(code, voter, answers));
}

/** Null removes this browser's entry. The page cannot provide a row key. */
export async function submitRow(code: string, cells: unknown) {
  return save(code, voter => changeRow(code, voter, cells));
}

/** Re-read after a reset or a change in another tab. Never pass free text to the frame. */
export async function myRow(code: string) {
  try {
    if (typeof code !== "string" || !codePattern.test(code)) throw new Error("LIVE_NOT_FOUND");
    const voter = (await cookies()).get(voterCookie)?.value;
    if (!voter || !voterPattern.test(voter)) return { row: null };
    const app = await findApp(code);
    if (!app?.table) throw new Error("LIVE_NOT_FOUND");
    const cells = await ownCells(app.id, voter);
    return { row: cells && publicCells(app.table, cells) };
  } catch (cause) {
    return { error: t(await requestLocale(), liveFailure(cause)[2]) };
  }
}

async function save(code: string, write: (voter: string) => Promise<void | LiveCells | null>): Promise<{ error?: string; row?: LiveCells | null }> {
  try {
    if (typeof code !== "string" || !codePattern.test(code)) throw new Error("LIVE_NOT_FOUND");
    const store = await cookies();
    const saved = store.get(voterCookie)?.value;
    const voter = saved && voterPattern.test(saved) ? saved : randomUUID();
    const row = await write(voter);
    store.set(voterCookie, voter, {
      httpOnly: true, sameSite: "lax", secure: process.env.NODE_ENV === "production",
      path: `/live/${code}`, maxAge: APP_LIFETIME_DAYS * 86_400,
    });
    return row === undefined ? {} : { row };
  } catch (cause) {
    return { error: t(await requestLocale(), liveFailure(cause)[2]) };
  }
}
