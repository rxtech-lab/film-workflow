CREATE TYPE "public"."publication_status" AS ENUM('awaiting_upload', 'transferring', 'processing', 'published', 'failed', 'removed');--> statement-breakpoint
CREATE TYPE "public"."publication_report_scope" AS ENUM('video', 'general');--> statement-breakpoint
CREATE TYPE "public"."social_account_status" AS ENUM('active', 'needs_reconnect');--> statement-breakpoint
CREATE TYPE "public"."social_platform" AS ENUM('youtube');--> statement-breakpoint
CREATE TABLE "publication_metrics" (
	"id" text PRIMARY KEY NOT NULL,
	"publication_id" text NOT NULL,
	"captured_at" timestamp with time zone NOT NULL,
	"views" bigint,
	"likes" bigint,
	"comments" bigint,
	"shares" bigint,
	"subscribers_gained" bigint,
	"watch_minutes" double precision,
	"average_view_seconds" double precision,
	"average_view_percent" double precision
);
--> statement-breakpoint
CREATE TABLE "publication_reports" (
	"id" text PRIMARY KEY NOT NULL,
	"user_id" text NOT NULL,
	"scope" "publication_report_scope" NOT NULL,
	"subject" text NOT NULL,
	"publication_id" text,
	"content" jsonb NOT NULL,
	"revision" integer DEFAULT 1 NOT NULL,
	"model" text,
	"metrics_through" timestamp with time zone,
	"created_at" timestamp with time zone NOT NULL,
	"updated_at" timestamp with time zone NOT NULL
);
--> statement-breakpoint
CREATE TABLE "publications" (
	"id" text PRIMARY KEY NOT NULL,
	"user_id" text NOT NULL,
	"platform" "social_platform" NOT NULL,
	"remote_account_id" text NOT NULL,
	"account_title" text NOT NULL,
	"status" "publication_status" DEFAULT 'awaiting_upload' NOT NULL,
	"fields" jsonb NOT NULL,
	"title" text NOT NULL,
	"language" text,
	"film_id" text,
	"film_title" text,
	"sequence_id" text,
	"sequence_name" text,
	"outline" text,
	"duration_seconds" double precision NOT NULL,
	"video_key" text,
	"video_type" text NOT NULL,
	"video_size_bytes" bigint NOT NULL,
	"thumbnail_key" text,
	"thumbnail_type" text,
	"upload_url_sealed" text,
	"uploaded_bytes" bigint DEFAULT 0 NOT NULL,
	"attempts" integer DEFAULT 0 NOT NULL,
	"locked_until" timestamp with time zone,
	"remote_id" text,
	"remote_url" text,
	"remote_visibility" text,
	"error_code" text,
	"error_message" text,
	"warning_code" text,
	"insights" jsonb DEFAULT '{}'::jsonb NOT NULL,
	"published_at" timestamp with time zone,
	"last_synced_at" timestamp with time zone,
	"next_sync_at" timestamp with time zone,
	"created_at" timestamp with time zone NOT NULL,
	"updated_at" timestamp with time zone NOT NULL
);
--> statement-breakpoint
CREATE TABLE "social_accounts" (
	"id" text PRIMARY KEY NOT NULL,
	"user_id" text NOT NULL,
	"platform" "social_platform" NOT NULL,
	"remote_account_id" text NOT NULL,
	"title" text NOT NULL,
	"handle" text,
	"avatar_url" text,
	"scopes" jsonb DEFAULT '[]'::jsonb NOT NULL,
	"access_token_sealed" text NOT NULL,
	"refresh_token_sealed" text,
	"access_token_expires_at" timestamp with time zone NOT NULL,
	"status" "social_account_status" DEFAULT 'active' NOT NULL,
	"created_at" timestamp with time zone NOT NULL,
	"updated_at" timestamp with time zone NOT NULL
);
--> statement-breakpoint
CREATE TABLE "social_oauth_sessions" (
	"state_hash" text PRIMARY KEY NOT NULL,
	"user_id" text NOT NULL,
	"platform" "social_platform" NOT NULL,
	"redirect_uri" text NOT NULL,
	"verifier_sealed" text NOT NULL,
	"code_sealed" text,
	"ticket_hash" text,
	"expires_at" timestamp with time zone NOT NULL,
	"created_at" timestamp with time zone NOT NULL
);
--> statement-breakpoint
ALTER TABLE "publication_metrics" ADD CONSTRAINT "publication_metrics_publication_id_publications_id_fk" FOREIGN KEY ("publication_id") REFERENCES "public"."publications"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "publication_reports" ADD CONSTRAINT "publication_reports_publication_id_publications_id_fk" FOREIGN KEY ("publication_id") REFERENCES "public"."publications"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
CREATE INDEX "publication_metrics_publication_captured_idx" ON "publication_metrics" USING btree ("publication_id","captured_at");--> statement-breakpoint
CREATE UNIQUE INDEX "publication_reports_user_subject_idx" ON "publication_reports" USING btree ("user_id","subject");--> statement-breakpoint
CREATE INDEX "publications_user_created_idx" ON "publications" USING btree ("user_id","created_at");--> statement-breakpoint
CREATE INDEX "publications_next_sync_idx" ON "publications" USING btree ("next_sync_at");--> statement-breakpoint
CREATE INDEX "publications_status_updated_idx" ON "publications" USING btree ("status","updated_at");--> statement-breakpoint
CREATE UNIQUE INDEX "social_accounts_user_platform_remote_idx" ON "social_accounts" USING btree ("user_id","platform","remote_account_id");--> statement-breakpoint
CREATE INDEX "social_oauth_sessions_expires_idx" ON "social_oauth_sessions" USING btree ("expires_at");