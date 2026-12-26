ALTER TABLE "classrooms" ADD COLUMN "exclusive_access" boolean DEFAULT false NOT NULL;--> statement-breakpoint
ALTER TABLE "classrooms" ADD COLUMN "exclusive_teacher_id" varchar(50);--> statement-breakpoint
ALTER TABLE "classrooms" ADD CONSTRAINT "classrooms_exclusive_teacher_id_users_id_fk" FOREIGN KEY ("exclusive_teacher_id") REFERENCES "public"."users"("id") ON DELETE set null ON UPDATE no action;--> statement-breakpoint
ALTER TABLE "classrooms" ADD CONSTRAINT "classrooms_exclusive_teacher_check" CHECK ("classrooms"."exclusive_access" OR "classrooms"."exclusive_teacher_id" IS NULL);