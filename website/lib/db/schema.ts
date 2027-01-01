import {
  bigint,
  doublePrecision,
  index,
  integer,
  jsonb,
  pgEnum,
  pgTable,
  primaryKey,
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

// MARK: - Social publishing

export const socialPlatformEnum = pgEnum("social_platform", ["youtube"]);
export const socialAccountStatusEnum = pgEnum("social_account_status", ["active", "needs_reconnect"]);
export const publicationStatusEnum = pgEnum("publication_status", [
  "awaiting_upload",
  "transferring",
  "processing",
  "published",
  "failed",
  "removed",
]);
export const reportScopeEnum = pgEnum("publication_report_scope", ["video", "general"]);

/**
 * A channel someone connected. Tokens are sealed with `lib/social/crypto.ts`
 * and never leave the server.
 */
export const socialAccounts = pgTable("social_accounts", {
  id: text("id").primaryKey(),
  userId: text("user_id").notNull(),
  platform: socialPlatformEnum("platform").notNull(),
  remoteAccountId: text("remote_account_id").notNull(),
  title: text("title").notNull(),
  handle: text("handle"),
  avatarUrl: text("avatar_url"),
  scopes: jsonb("scopes").$type<string[]>().notNull().default([]),
  accessTokenSealed: text("access_token_sealed").notNull(),
  refreshTokenSealed: text("refresh_token_sealed"),
  accessTokenExpiresAt: timestamp("access_token_expires_at", { withTimezone: true, mode: "date" }).notNull(),
  status: socialAccountStatusEnum("status").notNull().default("active"),
  ...timestamps(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
}, (table) => [
  uniqueIndex("social_accounts_user_platform_remote_idx").on(table.userId, table.platform, table.remoteAccountId),
]);

/**
 * One sign-in attempt. The callback only parks the code here and hands the
 * browser a one-time ticket; the signed-in app trades the ticket in. A link
 * passed to somebody else therefore cannot attach their channel to the sender.
 */
export const socialOauthSessions = pgTable("social_oauth_sessions", {
  stateHash: text("state_hash").primaryKey(),
  userId: text("user_id").notNull(),
  platform: socialPlatformEnum("platform").notNull(),
  redirectUri: text("redirect_uri").notNull(),
  verifierSealed: text("verifier_sealed").notNull(),
  codeSealed: text("code_sealed"),
  ticketHash: text("ticket_hash"),
  expiresAt: timestamp("expires_at", { withTimezone: true, mode: "date" }).notNull(),
  ...timestamps(),
}, (table) => [index("social_oauth_sessions_expires_idx").on(table.expiresAt)]);

/** Audience retention and traffic, replaced whole on each sync. */
export type PublicationInsights = {
  /** `ratio` is the position in the video, `watching` the share of viewers there (1 = all). */
  retention?: { ratio: number; watching: number }[];
  traffic?: { source: string; views: number }[];
};

/**
 * One video sent to a platform. It names the channel by its remote id rather
 * than by a foreign key, so disconnecting a channel keeps the history and
 * connecting it again picks the syncing back up.
 */
export const publications = pgTable("publications", {
  id: text("id").primaryKey(),
  userId: text("user_id").notNull(),
  platform: socialPlatformEnum("platform").notNull(),
  remoteAccountId: text("remote_account_id").notNull(),
  accountTitle: text("account_title").notNull(),
  status: publicationStatusEnum("status").notNull().default("awaiting_upload"),
  /** The submitted form, already validated by `lib/social/form-schema.ts`. */
  fields: jsonb("fields").$type<Record<string, unknown>>().notNull(),
  title: text("title").notNull(),
  language: text("language"),
  filmId: text("film_id"),
  filmTitle: text("film_title"),
  sequenceId: text("sequence_id"),
  sequenceName: text("sequence_name"),
  /** What is on screen when, as the app described it at publish time. Reports read it. */
  outline: text("outline"),
  durationSeconds: doublePrecision("duration_seconds").notNull(),
  videoKey: text("video_key"),
  videoType: text("video_type").notNull(),
  videoSizeBytes: bigint("video_size_bytes", { mode: "number" }).notNull(),
  thumbnailKey: text("thumbnail_key"),
  thumbnailType: text("thumbnail_type"),
  uploadUrlSealed: text("upload_url_sealed"),
  uploadedBytes: bigint("uploaded_bytes", { mode: "number" }).notNull().default(0),
  attempts: integer("attempts").notNull().default(0),
  lockedUntil: timestamp("locked_until", { withTimezone: true, mode: "date" }),
  remoteId: text("remote_id"),
  remoteUrl: text("remote_url"),
  /** What the platform reports, which can be stricter than what was asked for. */
  remoteVisibility: text("remote_visibility"),
  errorCode: text("error_code"),
  errorMessage: text("error_message"),
  /** Something that went wrong without stopping the publish, such as a refused thumbnail. */
  warningCode: text("warning_code"),
  insights: jsonb("insights").$type<PublicationInsights>().notNull().default({}),
  publishedAt: timestamp("published_at", { withTimezone: true, mode: "date" }),
  lastSyncedAt: timestamp("last_synced_at", { withTimezone: true, mode: "date" }),
  nextSyncAt: timestamp("next_sync_at", { withTimezone: true, mode: "date" }),
  ...timestamps(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
}, (table) => [
  index("publications_user_created_idx").on(table.userId, table.createdAt),
  index("publications_next_sync_idx").on(table.nextSyncAt),
  index("publications_status_updated_idx").on(table.status, table.updatedAt),
]);

/** One reading of a video's numbers. Null means the platform did not report it. */
export const publicationMetrics = pgTable("publication_metrics", {
  id: text("id").primaryKey(),
  publicationId: text("publication_id").notNull().references(() => publications.id, { onDelete: "cascade" }),
  capturedAt: timestamp("captured_at", { withTimezone: true, mode: "date" }).notNull(),
  views: bigint("views", { mode: "number" }),
  likes: bigint("likes", { mode: "number" }),
  comments: bigint("comments", { mode: "number" }),
  shares: bigint("shares", { mode: "number" }),
  subscribersGained: bigint("subscribers_gained", { mode: "number" }),
  watchMinutes: doublePrecision("watch_minutes"),
  averageViewSeconds: doublePrecision("average_view_seconds"),
  averageViewPercent: doublePrecision("average_view_percent"),
}, (table) => [index("publication_metrics_publication_captured_idx").on(table.publicationId, table.capturedAt)]);

/**
 * The AI-written report. There is one per video and one general report per
 * user; `subject` is the publication id, or "general". Writing it again
 * replaces the text and raises `revision`.
 */
export const publicationReports = pgTable("publication_reports", {
  id: text("id").primaryKey(),
  userId: text("user_id").notNull(),
  scope: reportScopeEnum("scope").notNull(),
  subject: text("subject").notNull(),
  publicationId: text("publication_id").references(() => publications.id, { onDelete: "cascade" }),
  content: jsonb("content").$type<import("@/lib/social/reports").ReportContent>().notNull(),
  revision: integer("revision").notNull().default(1),
  model: text("model"),
  /** The newest reading the report was written from. */
  metricsThrough: timestamp("metrics_through", { withTimezone: true, mode: "date" }),
  ...timestamps(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
}, (table) => [uniqueIndex("publication_reports_user_subject_idx").on(table.userId, table.subject)]);

/**
 * A small page for the audience of a live show: a vote, or a page the show's
 * agent designed. `code` is the public address. Everything else is reached
 * through the owner's account.
 */
export const liveApps = pgTable("live_apps", {
  id: text("id").primaryKey(),
  code: text("code").notNull().unique(),
  userId: text("user_id").notNull(),
  title: text("title").notNull(),
  fields: jsonb("fields").$type<import("@/lib/live/schema").LiveField[]>().notNull(),
  table: jsonb("data_table").$type<import("@/lib/live/schema").LiveTable>(),
  /** Untrusted HTML. It only ever runs in a sandboxed frame without network access. */
  page: text("page"),
  status: text("status").$type<"open" | "closed">().notNull().default("open"),
  expiresAt: timestamp("expires_at", { withTimezone: true, mode: "date" }).notNull(),
  ...timestamps(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
}, (table) => [index("live_apps_user_expires_idx").on(table.userId, table.expiresAt)]);

/** One answer per browser and field. Answering again replaces it. `voter` is a random id. */
export const liveAppAnswers = pgTable("live_app_answers", {
  appId: text("app_id").notNull().references(() => liveApps.id, { onDelete: "cascade" }),
  voter: text("voter").notNull(),
  fieldId: text("field_id").notNull(),
  value: text("value").notNull(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
}, (table) => [
  primaryKey({ columns: [table.appId, table.voter, table.fieldId] }),
  index("live_app_answers_tally_idx").on(table.appId, table.fieldId, table.value),
]);

/** Keep the browser identifier separate from cells. It never leaves the server. */
export const liveAppRows = pgTable("live_app_rows", {
  appId: text("app_id").notNull().references(() => liveApps.id, { onDelete: "cascade" }),
  voter: text("voter").notNull(),
  cells: jsonb("cells").$type<import("@/lib/live/schema").LiveCells>().notNull(),
  score: doublePrecision("score").notNull(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
}, (table) => [
  primaryKey({ columns: [table.appId, table.voter] }),
  index("live_app_rows_rank_idx").on(table.appId, table.score.desc(), table.updatedAt.desc(), table.voter),
]);

export type SocialAccountRow = typeof socialAccounts.$inferSelect;
export type PublicationRow = typeof publications.$inferSelect;
export type PublicationMetricRow = typeof publicationMetrics.$inferSelect;
export type PublicationReportRow = typeof publicationReports.$inferSelect;
export type LiveAppRow = typeof liveApps.$inferSelect;
