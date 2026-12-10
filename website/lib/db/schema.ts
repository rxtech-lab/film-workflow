import {
  bigint,
  index,
  integer,
  jsonb,
  pgEnum,
  pgTable,
  text,
  timestamp,
  uniqueIndex,
} from "drizzle-orm/pg-core";

export const capabilityEnum = pgEnum("capability", ["chat", "image", "speech", "music", "transcription", "translation", "video"]);
export const platformEnum = pgEnum("platform", ["macos", "ios"]);
export const jobStatusEnum = pgEnum("job_status", ["queued", "running", "succeeded", "failed", "cancelled"]);

function timestamps() {
  return {
    createdAt: timestamp("created_at", { withTimezone: true, mode: "date" }).notNull(),
  };
}

export const deviceSessions = pgTable("device_sessions", {
  id: text("id").primaryKey(),
  userId: text("user_id").notNull(),
  platform: platformEnum("platform").notNull(),
  appVersion: text("app_version"),
  deviceName: text("device_name"),
  lastSeenAt: timestamp("last_seen_at", { withTimezone: true, mode: "date" }).notNull(),
  ...timestamps(),
}, (table) => [index("device_sessions_user_seen_idx").on(table.userId, table.lastSeenAt)]);

export const aiJobs = pgTable("ai_jobs", {
  id: text("id").primaryKey(),
  userId: text("user_id").notNull(),
  reservationId: text("reservation_id"),
  capability: capabilityEnum("capability").notNull(),
  status: jobStatusEnum("status").notNull(),
  requestJson: jsonb("request_json").$type<Record<string, unknown>>().notNull(),
  resultObjectKey: text("result_object_key"),
  resultMeta: jsonb("result_meta").$type<Record<string, unknown> | null>(),
  errorCode: text("error_code"),
  errorMessage: text("error_message"),
  progressPercent: integer("progress_percent").notNull().default(0),
  ...timestamps(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
}, (table) => [index("ai_jobs_user_created_idx").on(table.userId, table.createdAt)]);

// MARK: - Marketplace

export const marketplaceKindEnum = pgEnum("marketplace_kind", [
  "footage",
  "remotion",
  "audio",
  "sound_effect",
  "font",
  "transition",
  "effect",
  "project_template",
]);
export type MarketplaceKind = (typeof marketplaceKindEnum.enumValues)[number];

/**
 * Admin-authored text in the languages the base columns are not written in,
 * keyed by locale then field: `{ "zh-Hans": { "title": "…" } }`. A locale with
 * no entry reads through to the base column, so a row is never blank in a
 * language nobody has translated yet. See `lib/i18n/translations.ts`.
 */
export type MarketplaceTranslations = import("@/lib/i18n/translations").Translations;

export const marketplaceItemStatusEnum = pgEnum("marketplace_item_status", ["draft", "published"]);
export type MarketplaceItemStatus = (typeof marketplaceItemStatusEnum.enumValues)[number];

/** Kind-specific facts the app needs before it downloads the content file. */
export type MarketplaceItemMetadata = {
  /** Footage, audio and preview video. */
  durationSeconds?: number;
  width?: number;
  height?: number;
  /** Fonts: the family name the text style picker should select. */
  fontFamily?: string;
  /** Effects and transitions: a summary of the CIFilter descriptor. */
  descriptor?: { filterName: string; parameterCount: number };
  /** Project templates and Remotion compositions: the first lines of the prompt, for the card. */
  promptExcerpt?: string;
  /** Footage: whether the content file is a still or a clip. Derived at finalize. */
  mediaType?: "image" | "video";
  tags?: string[];
  preview?: { durationSeconds?: number; width?: number; height?: number; mock?: boolean; startSeconds?: number };
  lyricTracks?: import("@/lib/marketplace/lyrics").LyricTrack[];
  template?: import("@/lib/marketplace/template").TemplateSummary;
};

/**
 * How one kind presents itself in the app's marketplace sidebar. One row per
 * `marketplace_kind` value, seeded with the labels and symbols the app used to
 * compile in; the app reads them off the wire so a rename or a new icon needs
 * no release. `icon` is an SF Symbol name, and the app falls back to its own
 * default when the running OS does not have the symbol.
 */
export const marketplaceKinds = pgTable("marketplace_kinds", {
  kind: marketplaceKindEnum("kind").primaryKey(),
  label: text("label").notNull(),
  icon: text("icon").notNull(),
  /** Sidebar order, low first; ties break on label. */
  sortOrder: integer("sort_order").notNull().default(0),
  /** `label` in the other locales the app ships. */
  translations: jsonb("translations").$type<MarketplaceTranslations>().notNull().default({}),
  ...timestamps(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
});

/**
 * A shelf inside one kind ("nature" footage, "lo-fi" music). `slug` is the
 * string the app filters and groups by on the wire; `name` is what people see.
 * Admins create these from the item form; items reference them by id so a
 * rename never touches the items. `icon` is an SF Symbol name, same contract
 * as `marketplace_kinds.icon`.
 */
export const marketplaceCategories = pgTable("marketplace_categories", {
  id: text("id").primaryKey(),
  kind: marketplaceKindEnum("kind").notNull(),
  slug: text("slug").notNull(),
  name: text("name").notNull(),
  icon: text("icon").notNull().default("folder"),
  /** `name` in the other locales the app ships. */
  translations: jsonb("translations").$type<MarketplaceTranslations>().notNull().default({}),
  ...timestamps(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
}, (table) => [
  uniqueIndex("marketplace_categories_kind_slug_idx").on(table.kind, table.slug),
]);

/**
 * One purchasable asset. Preview media are public R2 objects; the content
 * object is only ever handed out as a short-lived download URL after the
 * purchase check, so its key never reaches the wire.
 */
export const marketplaceItems = pgTable("marketplace_items", {
  id: text("id").primaryKey(),
  kind: marketplaceKindEnum("kind").notNull(),
  categoryId: text("category_id").notNull().references(() => marketplaceCategories.id, { onDelete: "restrict" }),
  title: text("title").notNull(),
  description: text("description").notNull().default(""),
  pricePoints: integer("price_points").notNull().default(0),
  previewImageKey: text("preview_image_key"),
  previewVideoKey: text("preview_video_key"),
  contentKey: text("content_key"),
  contentFilename: text("content_filename"),
  contentSizeBytes: bigint("content_size_bytes", { mode: "number" }),
  contentType: text("content_type"),
  metadata: jsonb("metadata").$type<MarketplaceItemMetadata>().notNull().default({}),
  /** `title` and `description` in the other locales the app ships. */
  translations: jsonb("translations").$type<MarketplaceTranslations>().notNull().default({}),
  status: marketplaceItemStatusEnum("status").notNull().default("draft"),
  createdBy: text("created_by").notNull(),
  ...timestamps(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
  publishedAt: timestamp("published_at", { withTimezone: true, mode: "date" }),
}, (table) => [
  index("marketplace_items_status_kind_idx").on(table.status, table.kind, table.createdAt),
  index("marketplace_items_kind_category_idx").on(table.kind, table.categoryId),
]);

/**
 * A user's entitlement to one item. Free items get a row with zero points so
 * the download check is the same either way. `(user_id, item_id)` is unique,
 * which is what makes a retried purchase land on the existing row instead of
 * charging twice.
 */
export const marketplacePurchases = pgTable("marketplace_purchases", {
  id: text("id").primaryKey(),
  userId: text("user_id").notNull(),
  itemId: text("item_id").notNull().references(() => marketplaceItems.id, { onDelete: "restrict" }),
  pointsCharged: integer("points_charged").notNull(),
  reservationId: text("reservation_id"),
  idempotencyKey: text("idempotency_key").notNull().unique(),
  ...timestamps(),
}, (table) => [
  uniqueIndex("marketplace_purchases_user_item_idx").on(table.userId, table.itemId),
  index("marketplace_purchases_user_created_idx").on(table.userId, table.createdAt),
]);

export type MarketplaceKindRow = typeof marketplaceKinds.$inferSelect;
export type MarketplaceCategoryRow = typeof marketplaceCategories.$inferSelect;
export type MarketplaceItemRow = typeof marketplaceItems.$inferSelect;
export type MarketplacePurchaseRow = typeof marketplacePurchases.$inferSelect;
