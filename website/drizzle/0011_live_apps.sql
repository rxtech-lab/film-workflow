CREATE TABLE "live_app_answers" (
	"app_id" text NOT NULL,
	"voter" text NOT NULL,
	"field_id" text NOT NULL,
	"value" text NOT NULL,
	"updated_at" timestamp with time zone NOT NULL,
	CONSTRAINT "live_app_answers_app_id_voter_field_id_pk" PRIMARY KEY("app_id","voter","field_id")
);
--> statement-breakpoint
CREATE TABLE "live_apps" (
	"id" text PRIMARY KEY NOT NULL,
	"code" text NOT NULL,
	"user_id" text NOT NULL,
	"title" text NOT NULL,
	"fields" jsonb NOT NULL,
	"page" text,
	"status" text DEFAULT 'open' NOT NULL,
	"expires_at" timestamp with time zone NOT NULL,
	"created_at" timestamp with time zone NOT NULL,
	"updated_at" timestamp with time zone NOT NULL,
	CONSTRAINT "live_apps_code_unique" UNIQUE("code")
);
--> statement-breakpoint
ALTER TABLE "live_app_answers" ADD CONSTRAINT "live_app_answers_app_id_live_apps_id_fk" FOREIGN KEY ("app_id") REFERENCES "public"."live_apps"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
CREATE INDEX "live_app_answers_tally_idx" ON "live_app_answers" USING btree ("app_id","field_id","value");--> statement-breakpoint
CREATE INDEX "live_apps_user_expires_idx" ON "live_apps" USING btree ("user_id","expires_at");