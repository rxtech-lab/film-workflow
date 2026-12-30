import { z } from "zod";

/**
 * The shape of an AI-written report. The app writes it with whichever model the
 * person picked and stores it here; the server only checks and keeps it.
 */
const line = z.string().trim().min(1);

const finding = z.object({
  title: line.max(200),
  detail: line.max(1200),
  /** Which of the video's numbers this rests on, such as `retention` or `views`. */
  metric: z.string().trim().max(60).nullish(),
});

export const suggestionTargets = ["hook", "pacing", "structure", "visuals", "audio", "captions", "title", "thumbnail", "description", "length", "topic", "other"] as const;

const suggestion = z.object({
  target: z.enum(suggestionTargets).catch("other"),
  title: line.max(200),
  detail: line.max(1200),
  /** Where in the video it applies, in seconds. */
  start_seconds: z.number().nonnegative().nullish(),
  end_seconds: z.number().nonnegative().nullish(),
});

export const reportContent = z.object({
  headline: line.max(300),
  summary: line.max(4000),
  strengths: z.array(finding).max(12).default([]),
  problems: z.array(finding).max(12).default([]),
  suggestions: z.array(suggestion).max(12).default([]),
});
export type ReportContent = z.infer<typeof reportContent>;

export const reportInput = z.object({
  content: reportContent,
  model: z.string().trim().max(200).nullish(),
  metrics_through: z.iso.datetime({ offset: true }).nullish(),
});

export const GENERAL_REPORT = "general";
