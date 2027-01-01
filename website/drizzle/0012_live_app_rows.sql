CREATE TABLE "live_app_rows" (
	"app_id" text NOT NULL,
	"voter" text NOT NULL,
	"cells" jsonb NOT NULL,
	"score" double precision NOT NULL,
	"updated_at" timestamp with time zone NOT NULL,
	CONSTRAINT "live_app_rows_app_id_voter_pk" PRIMARY KEY("app_id","voter")
);
--> statement-breakpoint
ALTER TABLE "live_apps" ADD COLUMN "data_table" jsonb;--> statement-breakpoint
ALTER TABLE "live_app_rows" ADD CONSTRAINT "live_app_rows_app_id_live_apps_id_fk" FOREIGN KEY ("app_id") REFERENCES "public"."live_apps"("id") ON DELETE cascade ON UPDATE no action;--> statement-breakpoint
CREATE INDEX "live_app_rows_rank_idx" ON "live_app_rows" USING btree ("app_id","score" DESC NULLS LAST,"updated_at" DESC NULLS LAST,"voter");