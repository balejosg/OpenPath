CREATE TABLE IF NOT EXISTS "classroom_enrollment_pins" (
	"id" uuid PRIMARY KEY DEFAULT gen_random_uuid() NOT NULL,
	"classroom_id" varchar(50) NOT NULL,
	"pin_hmac" varchar(64) NOT NULL,
	"pin_ciphertext" text NOT NULL,
	"created_by" varchar(50),
	"expires_at" timestamp with time zone NOT NULL,
	"revoked_at" timestamp with time zone,
	"use_count" integer DEFAULT 0 NOT NULL,
	"last_used_at" timestamp with time zone,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL,
	CONSTRAINT "classroom_enrollment_pins_pin_hmac_unique" UNIQUE("pin_hmac")
);
--> statement-breakpoint
DO $$
BEGIN
	IF NOT EXISTS (
		SELECT 1
		FROM pg_constraint
		WHERE conname = 'classroom_enrollment_pins_classroom_id_classrooms_id_fk'
	) THEN
		ALTER TABLE "classroom_enrollment_pins" ADD CONSTRAINT "classroom_enrollment_pins_classroom_id_classrooms_id_fk" FOREIGN KEY ("classroom_id") REFERENCES "public"."classrooms"("id") ON DELETE cascade ON UPDATE no action;
	END IF;
END $$;
--> statement-breakpoint
DO $$
BEGIN
	IF NOT EXISTS (
		SELECT 1
		FROM pg_constraint
		WHERE conname = 'classroom_enrollment_pins_created_by_users_id_fk'
	) THEN
		ALTER TABLE "classroom_enrollment_pins" ADD CONSTRAINT "classroom_enrollment_pins_created_by_users_id_fk" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id") ON DELETE set null ON UPDATE no action;
	END IF;
END $$;
--> statement-breakpoint
CREATE INDEX IF NOT EXISTS "classroom_enrollment_pins_classroom_created_idx" ON "classroom_enrollment_pins" USING btree ("classroom_id","created_at");
--> statement-breakpoint
CREATE INDEX IF NOT EXISTS "classroom_enrollment_pins_expires_idx" ON "classroom_enrollment_pins" USING btree ("expires_at");
