import { bigint, boolean, index, integer, jsonb, pgEnum, pgTable, text, timestamp, uniqueIndex } from "drizzle-orm/pg-core";
import { capabilityEnum } from "../lib/db/schema";

export * from "../lib/db/schema";

// Retain the retired tables in Drizzle Kit's schema so future migrations keep historical records.
export const unitKindEnum = pgEnum("unit_kind", ["tokens", "images", "characters", "audio_seconds", "audio_minutes", "video_seconds"]);

export const fundingScopeEnum = pgEnum("funding_scope", ["user", "platform"]);
export const usageStatusEnum = pgEnum("usage_status", ["pending", "settled", "needs_review"]);

export const usageEvents = pgTable("usage_events", {
  id: text("id").primaryKey(),
  userId: text("user_id"),
  reservationId: text("reservation_id"),
  fundingScope: fundingScopeEnum("funding_scope").notNull(),
  provider: text("provider").notNull(),
  feature: text("feature").notNull(),
  capability: capabilityEnum("capability").notNull(),
  unitKind: unitKindEnum("unit_kind"),
  unitCount: integer("unit_count"),
  model: text("model"),
  externalId: text("external_id"),
  usage: jsonb("usage"),
  providerCredits: integer("provider_credits"),
  costNanoUsd: bigint("cost_nano_usd", { mode: "number" }).notNull(),
  chargedPoints: integer("charged_points").notNull().default(0),
  status: usageStatusEnum("status").notNull(),
  idempotencyKey: text("idempotency_key").notNull().unique(),
  createdAt: timestamp("created_at", { withTimezone: true, mode: "date" }).notNull(),
  settledAt: timestamp("settled_at", { withTimezone: true, mode: "date" }),
}, (table) => [
  index("usage_events_user_created_idx").on(table.userId, table.createdAt),
  index("usage_events_user_capability_idx").on(table.userId, table.capability, table.createdAt),
  index("usage_events_external_idx").on(table.provider, table.externalId),
]);

export const catalogModels = pgTable("catalog_models", {
  id: text("id").primaryKey(),
  modelId: text("model_id").notNull(),
  capability: capabilityEnum("capability").notNull(),
  displayNameOverride: text("display_name_override"),
  enabled: boolean("enabled").notNull().default(true),
  isDefault: boolean("is_default").notNull().default(false),
  sortOrder: integer("sort_order").notNull().default(0),
  createdAt: timestamp("created_at", { withTimezone: true, mode: "date" }).notNull(),
  updatedAt: timestamp("updated_at", { withTimezone: true, mode: "date" }).notNull(),
}, (table) => [
  uniqueIndex("catalog_models_capability_model_idx").on(table.capability, table.modelId),
  index("catalog_models_capability_order_idx").on(table.capability, table.sortOrder),
]);
