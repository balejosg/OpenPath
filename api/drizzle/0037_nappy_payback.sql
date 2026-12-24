ALTER TABLE "classrooms" ADD COLUMN "vm_internet_blocked" boolean DEFAULT true NOT NULL;--> statement-breakpoint
ALTER TABLE "classrooms" ADD COLUMN "vm_internet_allowed_until" timestamp with time zone;--> statement-breakpoint
ALTER TABLE "classrooms" ADD COLUMN "vm_internet_bound_group_id" varchar(50);--> statement-breakpoint
ALTER TABLE "classrooms" ADD COLUMN "vm_internet_bound_group_source" varchar(16);