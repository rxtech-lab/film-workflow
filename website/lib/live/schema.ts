import { z } from "zod";

export const MAX_PAGE_BYTES = 100_000;
export const MAX_TEXT = 280;
export const APP_LIFETIME_DAYS = 30;
export const MAX_APPS_PER_USER = 50;
/** Across all browsers. Far beyond a real show, and a bound on what a script can store. */
export const MAX_ANSWERS_PER_APP = 200_000;

const label = (length: number) => z.string().trim().min(1).max(length);
const fieldId = z.string().regex(/^[a-z][a-z0-9_]{0,31}$/);
const optionId = z.string().regex(/^[a-z0-9_]{1,32}$/);

const field = z.object({
  id: fieldId,
  kind: z.enum(["choice", "rating", "text"]),
  label: label(160),
  options: z.array(z.object({ id: optionId, label: label(80) })).max(12).default([]),
}).superRefine((value, context) => {
  const choices = value.kind === "choice" ? value.options.length >= 2 : value.options.length === 0;
  if (!choices || new Set(value.options.map(option => option.id)).size !== value.options.length) {
    context.addIssue({ code: "custom", message: "Invalid options" });
  }
});

export type LiveField = z.infer<typeof field>;

/** One structured entry per browser. Free text is always private to the host. */
const column = z.object({
  id: fieldId.refine(id => id !== "constructor" && id !== "prototype"),
  label: label(60),
  kind: z.enum(["number", "boolean", "choice", "text"]),
  options: z.array(label(48)).max(12).default([]),
}).strict().refine(({ kind, options }) => kind === "choice"
  ? options.length >= 2 && new Set(options).size === options.length : options.length === 0);

const tableSchema = z.object({
  name: label(60),
  columns: z.array(column).min(1).max(12),
  rankBy: fieldId.optional(),
}).strict().refine(({ columns, rankBy }) => new Set(columns.map(c => c.id)).size === columns.length
  && (!rankBy || columns.some(c => c.id === rankBy && c.kind === "number")));

export type LiveTable = z.infer<typeof tableSchema>;
export type LiveCells = Record<string, string | number | boolean>;
export const TABLE_PAGE_SIZE = 50;

/** Validate full replacements, including writes that bypass the generated page. */
export function readCells(table: LiveTable, input: unknown): LiveCells | null {
  if (!input || typeof input !== "object" || Array.isArray(input) ||
    Object.keys(input).length !== table.columns.length) return null;
  const cells: LiveCells = {};
  for (const { id, kind, options } of table.columns) {
    if (!Object.hasOwn(input, id)) return null;
    const value = (input as Record<string, unknown>)[id];
    if (kind === "number" && typeof value === "number" && Number.isFinite(value) && Math.abs(value) <= 1_000_000_000) cells[id] = value;
    else if (kind === "boolean" && typeof value === "boolean") cells[id] = value;
    else if (kind === "choice" && typeof value === "string" && options.includes(value)) cells[id] = value;
    else if (kind === "text" && typeof value === "string" && value.length <= MAX_TEXT && !value.includes("\0")) cells[id] = value.trim();
    else return null;
  }
  return cells;
}

export function publicCells(table: LiveTable, cells: LiveCells): LiveCells {
  return Object.fromEntries(table.columns.filter(c => c.kind !== "text").map(c => [c.id, cells[c.id]]));
}

export const liveDraftSchema = z.object({
  title: label(80),
  fields: z.array(field).max(6).default([]).refine(fields => new Set(fields.map(item => item.id)).size === fields.length),
  table: tableSchema.optional(),
  page: z.string().min(1).refine(page => new TextEncoder().encode(page).length <= MAX_PAGE_BYTES).nullish(),
}).refine(draft => draft.table ? !!draft.page : draft.fields.length > 0);
export type LiveDraft = z.infer<typeof liveDraftSchema>;

export const liveChangeSchema = z.object({
  status: z.enum(["open", "closed"]).optional(),
  reset: z.literal(true).optional(),
}).refine(change => change.status !== undefined || change.reset !== undefined);

export const codePattern = /^[a-z0-9]{8}$/;

/**
 * Answers come from strangers, some through a page an agent wrote. Only known
 * fields with possible values are kept; anything else rejects the submission.
 */
export function readAnswers(fields: LiveField[], input: unknown): Map<string, string> | null {
  const parsed = z.record(z.string(), z.union([z.string().max(2000), z.number()])).safeParse(input);
  if (!parsed.success) return null;
  const answers = new Map<string, string>();
  for (const [id, raw] of Object.entries(parsed.data)) {
    const field = fields.find(item => item.id === id);
    if (!field) return null;
    const value = String(raw).trim();
    if (field.kind === "choice" && !field.options.some(option => option.id === value)) return null;
    if (field.kind === "rating" && !/^[1-5]$/.test(value)) return null;
    if (field.kind === "text" && (value.length === 0 || value.length > MAX_TEXT)) return null;
    answers.set(id, value);
  }
  return answers.size > 0 ? answers : null;
}

export type Tally = { fieldId: string; value: string; count: number };
export type LiveResults = {
  table?: { total: number; rows: LiveCells[] };
  title: string;
  url: string;
  open: boolean;
  total: number;
  fields: {
    id: string; kind: LiveField["kind"]; label: string; total: number; average: number;
    options: { id: string; label: string; count: number; share: number }[];
  }[];
};

/** What the page, the app and the on-air graphics read. It never holds what people wrote. */
export function summarize(app: { title: string; fields: LiveField[]; open: boolean; url: string }, tallies: Tally[], voters: number): LiveResults {
  return {
    title: app.title, url: app.url, open: app.open, total: voters,
    fields: app.fields.map(field => {
      const own = tallies.filter(tally => tally.fieldId === field.id);
      const count = (value: string) => own.find(tally => tally.value === value)?.count ?? 0;
      const total = own.reduce((sum, tally) => sum + tally.count, 0);
      const points = field.kind === "rating" ? own.reduce((sum, tally) => sum + Number(tally.value) * tally.count, 0) : 0;
      return {
        id: field.id, kind: field.kind, label: field.label, total,
        average: total > 0 ? points / total : 0,
        options: field.options.map(option => ({ ...option, count: count(option.id), share: total > 0 ? count(option.id) / total : 0 })),
      };
    }),
  };
}
