ALTER TABLE "whitelist_rules" ADD COLUMN "expires_at" timestamp with time zone;--> statement-breakpoint
ALTER TABLE "whitelist_rules" ADD COLUMN "bound_classroom_id" varchar(50);--> statement-breakpoint
ALTER TABLE "whitelist_rules" ADD COLUMN "bound_group_source" varchar(20);--> statement-breakpoint
ALTER TABLE "whitelist_rules" ADD COLUMN "restore_disabled" boolean DEFAULT false NOT NULL;--> statement-breakpoint
ALTER TABLE "whitelist_rules" ADD CONSTRAINT "whitelist_rules_bound_classroom_id_classrooms_id_fk" FOREIGN KEY ("bound_classroom_id") REFERENCES "public"."classrooms"("id") ON DELETE set null ON UPDATE no action;--> statement-breakpoint
CREATE INDEX "whitelist_rules_expires_idx" ON "whitelist_rules" USING btree ("expires_at") WHERE "whitelist_rules"."expires_at" IS NOT NULL;--> statement-breakpoint
ALTER TABLE "whitelist_rules" ADD CONSTRAINT "whitelist_rules_bound_group_source_expires_check" CHECK ("whitelist_rules"."bound_group_source" IS NULL OR "whitelist_rules"."expires_at" IS NOT NULL);--> statement-breakpoint
ALTER TABLE "whitelist_rules" ADD CONSTRAINT "whitelist_rules_restore_disabled_expires_check" CHECK (NOT "whitelist_rules"."restore_disabled" OR "whitelist_rules"."expires_at" IS NOT NULL);