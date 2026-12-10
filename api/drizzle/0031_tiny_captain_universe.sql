CREATE TABLE IF NOT EXISTS "agent_release_bundles" (
	"build" varchar(64) PRIMARY KEY NOT NULL,
	"sha256" varchar(64) NOT NULL,
	"size" integer NOT NULL,
	"file_count" integer NOT NULL,
	"signature" text,
	"content" "bytea" NOT NULL
);
--> statement-breakpoint
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'agent_release_bundles_build_agent_releases_build_fk'
  ) THEN
    ALTER TABLE "agent_release_bundles" ADD CONSTRAINT "agent_release_bundles_build_agent_releases_build_fk" FOREIGN KEY ("build") REFERENCES "public"."agent_releases"("build") ON DELETE cascade ON UPDATE no action;
  END IF;
END $$;
