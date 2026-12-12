CREATE TABLE IF NOT EXISTS "role_groups" (
	"role_id" varchar(50) NOT NULL,
	"group_id" varchar(50) NOT NULL,
	"created_at" timestamp with time zone DEFAULT now() NOT NULL,
	CONSTRAINT "role_groups_role_id_group_id_pk" PRIMARY KEY("role_id","group_id")
);
--> statement-breakpoint
DO $$
BEGIN
	IF NOT EXISTS (
		SELECT 1
		FROM pg_constraint
		WHERE conname = 'role_groups_role_id_roles_id_fk'
	) THEN
		ALTER TABLE "role_groups" ADD CONSTRAINT "role_groups_role_id_roles_id_fk" FOREIGN KEY ("role_id") REFERENCES "public"."roles"("id") ON DELETE cascade ON UPDATE no action;
	END IF;
END $$;
--> statement-breakpoint
DO $$
BEGIN
	IF NOT EXISTS (
		SELECT 1
		FROM pg_constraint
		WHERE conname = 'role_groups_group_id_whitelist_groups_id_fk'
	) THEN
		ALTER TABLE "role_groups" ADD CONSTRAINT "role_groups_group_id_whitelist_groups_id_fk" FOREIGN KEY ("group_id") REFERENCES "public"."whitelist_groups"("id") ON DELETE cascade ON UPDATE no action;
	END IF;
END $$;
--> statement-breakpoint
CREATE INDEX IF NOT EXISTS "role_groups_role_id_idx" ON "role_groups" USING btree ("role_id");
--> statement-breakpoint
CREATE INDEX IF NOT EXISTS "role_groups_group_id_idx" ON "role_groups" USING btree ("group_id");
--> statement-breakpoint
INSERT INTO "role_groups" ("role_id", "group_id")
SELECT DISTINCT r."id", wg."id"
FROM "roles" AS r
CROSS JOIN LATERAL unnest(COALESCE(r."group_ids", ARRAY[]::text[])) AS raw("group_id")
INNER JOIN "whitelist_groups" AS wg
	ON wg."id" = btrim(raw."group_id")
WHERE btrim(raw."group_id") <> ''
ON CONFLICT ("role_id", "group_id") DO NOTHING;
--> statement-breakpoint
DO $$
DECLARE
	skipped_count integer;
BEGIN
	SELECT COUNT(*)::integer INTO skipped_count
	FROM "roles" AS r
	CROSS JOIN LATERAL unnest(COALESCE(r."group_ids", ARRAY[]::text[])) AS raw("group_id")
	LEFT JOIN "whitelist_groups" AS wg
		ON wg."id" = btrim(raw."group_id")
	WHERE btrim(raw."group_id") = '' OR wg."id" IS NULL;

	IF skipped_count > 0 THEN
		RAISE NOTICE 'role_groups backfill skipped % blank or orphaned roles.group_ids entries', skipped_count;
	END IF;
END $$;
