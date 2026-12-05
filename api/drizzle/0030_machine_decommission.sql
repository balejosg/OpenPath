ALTER TABLE "machines" ADD COLUMN IF NOT EXISTS "decommission_command_id" varchar(64);--> statement-breakpoint
ALTER TABLE "machines" ADD COLUMN IF NOT EXISTS "decommission_requested_at" timestamp with time zone;--> statement-breakpoint
ALTER TABLE "machines" ADD COLUMN IF NOT EXISTS "decommission_requested_by" varchar(50);--> statement-breakpoint
ALTER TABLE "machines" ADD COLUMN IF NOT EXISTS "decommission_started_at" timestamp with time zone;--> statement-breakpoint
ALTER TABLE "machines" ADD COLUMN IF NOT EXISTS "decommission_attempt" integer;--> statement-breakpoint
ALTER TABLE "machines" ADD COLUMN IF NOT EXISTS "decommission_failed_at" timestamp with time zone;--> statement-breakpoint
ALTER TABLE "machines" ADD COLUMN IF NOT EXISTS "decommission_last_error" varchar(500);--> statement-breakpoint
CREATE UNIQUE INDEX IF NOT EXISTS "machines_decommission_command_id_idx" ON "machines" USING btree ("decommission_command_id") WHERE "machines"."decommission_command_id" IS NOT NULL;