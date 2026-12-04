CREATE TABLE IF NOT EXISTS "user_favorite_classrooms" (
	"user_id" varchar(50) NOT NULL,
	"classroom_id" varchar(50) NOT NULL,
	"created_at" timestamp with time zone DEFAULT now(),
	CONSTRAINT "user_favorite_classrooms_user_id_classroom_id_pk" PRIMARY KEY("user_id","classroom_id")
);
--> statement-breakpoint
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'user_favorite_classrooms_user_id_users_id_fk'
  ) THEN
    ALTER TABLE "user_favorite_classrooms" ADD CONSTRAINT "user_favorite_classrooms_user_id_users_id_fk" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE cascade ON UPDATE no action;
  END IF;
END $$;--> statement-breakpoint
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'user_favorite_classrooms_classroom_id_classrooms_id_fk'
  ) THEN
    ALTER TABLE "user_favorite_classrooms" ADD CONSTRAINT "user_favorite_classrooms_classroom_id_classrooms_id_fk" FOREIGN KEY ("classroom_id") REFERENCES "public"."classrooms"("id") ON DELETE cascade ON UPDATE no action;
  END IF;
END $$;
