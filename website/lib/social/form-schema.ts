import { z } from "zod";
import { DEFAULT_LOCALE, type Locale } from "@/lib/i18n/locale";
import { t, type MessageKey } from "@/lib/i18n/messages";
import type { SocialPlatform } from "./platforms";

/**
 * What each platform asks for before a video can be published, as JSON Schema.
 *
 * The app draws the form from this and the server checks the answers against
 * the same limits, so a field added here reaches people without an app update.
 * The `x-` keywords are ours: `x-order` keeps the fields in order (JSON objects
 * have none), `x-widget` picks the control and `x-generate` says which kind of
 * model can fill the field in, with `x-instructions` telling it how.
 */
export type PublishFieldSchema = {
  type: "string" | "boolean" | "array";
  title: string;
  description?: string;
  default?: string | boolean | string[];
  minLength?: number;
  maxLength?: number;
  items?: { type: "string" };
  oneOf?: { const: string; title: string }[];
  "x-widget": "text" | "multiline" | "tags" | "select" | "toggle" | "image";
  "x-generate"?: "text" | "image";
  "x-instructions"?: string;
  /** Tags: the most characters all of them may add up to. */
  "x-max-total-length"?: number;
  /** Images: the size to export at, and the limit the platform enforces. */
  /** Counted in UTF-8, so it bites long before `maxLength` outside Latin scripts. */
  "x-max-bytes"?: number;
  pattern?: string;
  "x-pattern-message"?: string;
  "x-image"?: { width: number; height: number; "max-bytes": number };
};

export type PublishFormSchema = {
  type: "object";
  title: string;
  required: string[];
  properties: Record<string, PublishFieldSchema>;
  "x-order": string[];
};

/** YouTube's fixed category ids. */
const youtubeCategories = ["1", "2", "10", "15", "17", "19", "20", "22", "23", "24", "25", "26", "27", "28", "29"] as const;
const visibilities = ["public", "unlisted", "private"] as const;

const NO_BRACKETS = "^[^<>]*$";

export const YOUTUBE_LIMITS = { title: 100, descriptionBytes: 5000, tags: 500, thumbnailBytes: 2 * 1024 * 1024 } as const;

function youtubeForm(locale: Locale): PublishFormSchema {
  const text = (key: MessageKey) => t(locale, key);
  return {
    type: "object",
    title: "YouTube",
    required: ["title", "visibility", "category", "made_for_kids"],
    "x-order": ["thumbnail", "title", "description", "tags", "visibility", "category", "made_for_kids", "synthetic_media"],
    properties: {
      thumbnail: {
        type: "string",
        title: text("social.form.thumbnail"),
        description: text("social.form.thumbnail.help"),
        "x-widget": "image",
        "x-generate": "image",
        "x-instructions": "A 16:9 YouTube thumbnail that reads clearly at 320 pixels wide: one obvious subject, strong contrast, at most five words of text, nothing important in the bottom right corner where the duration is shown.",
        "x-image": { width: 1280, height: 720, "max-bytes": YOUTUBE_LIMITS.thumbnailBytes },
      },
      title: {
        type: "string",
        title: text("social.form.title"),
        minLength: 1,
        maxLength: YOUTUBE_LIMITS.title,
        pattern: NO_BRACKETS,
        "x-pattern-message": text("social.invalid.brackets"),
        "x-widget": "text",
        "x-generate": "text",
        "x-instructions": "A YouTube title of at most 100 characters, ideally under 60 so it is not cut off. Put the most specific words first. Promise only what the video delivers. No angle brackets, no hashtags, no all-caps.",
      },
      description: {
        type: "string",
        title: text("social.form.description"),
        maxLength: YOUTUBE_LIMITS.descriptionBytes,
        pattern: NO_BRACKETS,
        "x-pattern-message": text("social.invalid.brackets"),
        "x-max-bytes": YOUTUBE_LIMITS.descriptionBytes,
        "x-widget": "multiline",
        "x-generate": "text",
        "x-instructions": "A YouTube description. The first two lines appear above the fold, so say there what the viewer gets. Then a short summary, and chapters as \"0:00 Name\" lines only when the video has at least three distinct parts of ten seconds or longer. No invented links, no angle brackets.",
      },
      tags: {
        type: "array",
        title: text("social.form.tags"),
        items: { type: "string" },
        "x-max-total-length": YOUTUBE_LIMITS.tags,
        "x-widget": "tags",
        "x-generate": "text",
        "x-instructions": "Five to twelve YouTube tags: the topic, close synonyms and common misspellings. 500 characters in total at most.",
      },
      visibility: {
        type: "string",
        title: text("social.form.visibility"),
        default: "public",
        oneOf: visibilities.map((value) => ({ const: value, title: text(`social.visibility.${value}`) })),
        "x-widget": "select",
      },
      category: {
        type: "string",
        title: text("social.form.category"),
        default: "22",
        oneOf: youtubeCategories.map((value) => ({ const: value, title: text(`social.youtube.category.${value}`) })),
        "x-widget": "select",
        "x-generate": "text",
        "x-instructions": "Choose the closest category. Answer with its id.",
      },
      made_for_kids: {
        type: "boolean",
        title: text("social.form.madeForKids"),
        description: text("social.form.madeForKids.help"),
        default: false,
        "x-widget": "toggle",
      },
      synthetic_media: {
        type: "boolean",
        title: text("social.form.syntheticMedia"),
        description: text("social.form.syntheticMedia.help"),
        default: false,
        "x-widget": "toggle",
      },
    },
  };
}

export function publishForm(platform: SocialPlatform, locale: Locale = DEFAULT_LOCALE): PublishFormSchema {
  switch (platform) {
    case "youtube":
      return youtubeForm(locale);
  }
}

// MARK: - Checking what came back

export type YouTubeFields = z.infer<typeof youtubeFields>;

/** How YouTube counts tags: commas between them, and quotes around any with a space. */
export function youtubeTagLength(tags: string[]) {
  return tags.reduce((total, tag) => total + tag.length + (tag.includes(" ") ? 2 : 0), Math.max(0, tags.length - 1));
}

const noBrackets = (value: string) => new RegExp(NO_BRACKETS).test(value);

const youtubeFields = z.object({
  title: z.string().trim().min(1, "social.invalid.required").refine((value) => value.length <= YOUTUBE_LIMITS.title, "social.invalid.tooLong").refine(noBrackets, "social.invalid.brackets"),
  description: z.string().trim().default("").refine((value) => Buffer.byteLength(value, "utf8") <= YOUTUBE_LIMITS.descriptionBytes, "social.invalid.tooLong").refine(noBrackets, "social.invalid.brackets"),
  tags: z.array(z.string().trim().transform((tag) => tag.replace(/^#/, "").replace(/,/g, " ").trim())).default([])
    .transform((tags) => [...new Set(tags.filter(Boolean))])
    .refine((tags) => youtubeTagLength(tags) <= YOUTUBE_LIMITS.tags, "social.invalid.tooLong")
    .refine((tags) => tags.every(noBrackets), "social.invalid.brackets"),
  visibility: z.enum(visibilities, "social.invalid.choice"),
  category: z.enum(youtubeCategories, "social.invalid.choice"),
  made_for_kids: z.boolean("social.invalid.required"),
  synthetic_media: z.boolean("social.invalid.required").default(false),
});

/** The accepted values, or a message for each field that needs changing. */
export function parsePublishFields(platform: SocialPlatform, values: unknown, locale: Locale):
  | { ok: true; fields: YouTubeFields }
  | { ok: false; errors: Record<string, string> } {
  switch (platform) {
    case "youtube": {
      const parsed = youtubeFields.safeParse(values);
      if (parsed.success) return { ok: true, fields: parsed.data };
      const errors: Record<string, string> = {};
      for (const issue of parsed.error.issues) {
        const field = String(issue.path[0] ?? "title");
        const key = issue.message.startsWith("social.invalid.") ? issue.message as MessageKey : "social.invalid.required";
        errors[field] ??= t(locale, key);
      }
      return { ok: false, errors };
    }
  }
}
