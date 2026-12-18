CREATE TABLE IF NOT EXISTS "classroom_app_requests" (
	"id" varchar(50) PRIMARY KEY NOT NULL,
	"classroom_id" varchar(50) NOT NULL,
	"publisher_name" text NOT NULL,
	"product_name" text NOT NULL,
	"display_name" varchar(255) NOT NULL,
	"sample_binary" varchar(255) NOT NULL,
	"reason" text,
	"client_version" varchar(50),
	"status" varchar(20) DEFAULT 'pending' NOT NULL,
	"request_count" integer DEFAULT 1 NOT NULL,
	"machine_hostnames" text[] DEFAULT '{}'::text[] NOT NULL,
	"created_at" timestamp with time zone DEFAULT now(),
	"updated_at" timestamp with time zone DEFAULT now(),
	"resolved_at" timestamp with time zone,
	"resolved_by" varchar(255),
	"resolution_note" text
);
--> statement-breakpoint
CREATE TABLE IF NOT EXISTS "classroom_approved_apps" (
	"id" varchar(50) PRIMARY KEY NOT NULL,
	"classroom_id" varchar(50) NOT NULL,
	"publisher_name" text NOT NULL,
	"product_name" text NOT NULL,
	"approved_by" varchar(255) NOT NULL,
	"approved_at" timestamp with time zone DEFAULT now(),
	"source_request_id" varchar(50),
	CONSTRAINT "classroom_approved_apps_classroom_publisher_product_key" UNIQUE("classroom_id","publisher_name","product_name")
);
--> statement-breakpoint
DO $$ BEGIN
	ALTER TABLE "classroom_app_requests" ADD CONSTRAINT "classroom_app_requests_classroom_id_classrooms_id_fk" FOREIGN KEY ("classroom_id") REFERENCES "public"."classrooms"("id") ON DELETE cascade ON UPDATE no action;
EXCEPTION
	WHEN duplicate_object THEN NULL;
END $$;--> statement-breakpoint
DO $$ BEGIN
	ALTER TABLE "classroom_approved_apps" ADD CONSTRAINT "classroom_approved_apps_classroom_id_classrooms_id_fk" FOREIGN KEY ("classroom_id") REFERENCES "public"."classrooms"("id") ON DELETE cascade ON UPDATE no action;
EXCEPTION
	WHEN duplicate_object THEN NULL;
END $$;--> statement-breakpoint
DO $$ BEGIN
	ALTER TABLE "classroom_approved_apps" ADD CONSTRAINT "classroom_approved_apps_source_request_id_classroom_app_requests_id_fk" FOREIGN KEY ("source_request_id") REFERENCES "public"."classroom_app_requests"("id") ON DELETE set null ON UPDATE no action;
EXCEPTION
	WHEN duplicate_object THEN NULL;
END $$;--> statement-breakpoint
CREATE UNIQUE INDEX IF NOT EXISTS "classroom_app_requests_pending_unique" ON "classroom_app_requests" USING btree ("classroom_id","publisher_name","product_name") WHERE "classroom_app_requests"."status" = 'pending';--> statement-breakpoint
CREATE INDEX IF NOT EXISTS "classroom_app_requests_classroom_status_created_idx" ON "classroom_app_requests" USING btree ("classroom_id","status","created_at");