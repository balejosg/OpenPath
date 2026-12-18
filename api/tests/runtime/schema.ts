import { readFileSync } from 'node:fs';

import { sql } from 'drizzle-orm';

import { db } from '../../src/db/index.js';
import { seedBaselineWhitelistGroups } from '../fixtures.js';

export async function ensureSchedulesOneOffSchema(): Promise<void> {
  const ensureSchedules = [
    'CREATE TABLE IF NOT EXISTS "schedules" (\n' +
      '  "id" uuid PRIMARY KEY DEFAULT gen_random_uuid() NOT NULL,\n' +
      '  "classroom_id" varchar(50) NOT NULL,\n' +
      '  "teacher_id" varchar(50) NOT NULL,\n' +
      '  "group_id" varchar(100) NOT NULL,\n' +
      '  "day_of_week" integer,\n' +
      '  "start_time" time,\n' +
      '  "end_time" time,\n' +
      '  "start_at" timestamp with time zone,\n' +
      '  "end_at" timestamp with time zone,\n' +
      '  "recurrence" varchar(20) DEFAULT \'weekly\',\n' +
      '  "created_at" timestamp with time zone DEFAULT now(),\n' +
      '  "updated_at" timestamp with time zone DEFAULT now()\n' +
      ');',
    'ALTER TABLE "schedules" ADD COLUMN IF NOT EXISTS "start_at" timestamp with time zone;',
    'ALTER TABLE "schedules" ADD COLUMN IF NOT EXISTS "end_at" timestamp with time zone;',
    'ALTER TABLE "schedules" ALTER COLUMN "day_of_week" DROP NOT NULL;',
    'ALTER TABLE "schedules" ALTER COLUMN "start_time" DROP NOT NULL;',
    'ALTER TABLE "schedules" ALTER COLUMN "end_time" DROP NOT NULL;',
  ];

  for (const stmt of ensureSchedules) {
    await db.execute(sql.raw(stmt));
  }
}

async function ensureMachineExemptionsSchema(): Promise<void> {
  const ensureMachineExemptions = [
    'CREATE TABLE IF NOT EXISTS "machine_exemptions" (\n' +
      '  "id" varchar(50) PRIMARY KEY NOT NULL,\n' +
      '  "machine_id" varchar(50) NOT NULL,\n' +
      '  "classroom_id" varchar(50) NOT NULL,\n' +
      '  "schedule_id" uuid,\n' +
      '  "source" varchar(20) DEFAULT \'schedule\' NOT NULL,\n' +
      '  "reason" text,\n' +
      '  "created_by" varchar(50),\n' +
      '  "created_at" timestamp with time zone DEFAULT now(),\n' +
      '  "expires_at" timestamp with time zone NOT NULL,\n' +
      '  CONSTRAINT "machine_exemptions_source_schedule_id_check" CHECK ("source" IN (\'schedule\', \'operational\') AND (("source" = \'schedule\' AND "schedule_id" IS NOT NULL) OR ("source" = \'operational\' AND "schedule_id" IS NULL)))\n' +
      ');',
    'ALTER TABLE "machine_exemptions" ALTER COLUMN "schedule_id" DROP NOT NULL;',
    'ALTER TABLE "machine_exemptions" ADD COLUMN IF NOT EXISTS "source" varchar(20) DEFAULT \'schedule\' NOT NULL;',
    'ALTER TABLE "machine_exemptions" ADD COLUMN IF NOT EXISTS "reason" text;',
    'ALTER TABLE "machine_exemptions" ADD COLUMN IF NOT EXISTS "group_id" varchar(50);',
    'ALTER TABLE "machine_exemptions" DROP CONSTRAINT IF EXISTS "machine_exemptions_machine_schedule_expires_key";',
    'DROP INDEX IF EXISTS "machine_exemptions_machine_schedule_expires_key";',
    'DROP INDEX IF EXISTS "machine_exemptions_machine_operational_expires_key";',
    'CREATE UNIQUE INDEX IF NOT EXISTS "machine_exemptions_machine_schedule_expires_key" ON "machine_exemptions" ("machine_id","schedule_id","expires_at") WHERE "source" = \'schedule\';',
    'CREATE UNIQUE INDEX IF NOT EXISTS "machine_exemptions_machine_operational_expires_key" ON "machine_exemptions" ("machine_id","expires_at") WHERE "source" = \'operational\' AND "schedule_id" IS NULL;',
    'ALTER TABLE "machine_exemptions" DROP CONSTRAINT IF EXISTS "machine_exemptions_source_schedule_id_check";',
    'ALTER TABLE "machine_exemptions" ADD CONSTRAINT "machine_exemptions_source_schedule_id_check" CHECK ("source" IN (\'schedule\', \'operational\') AND (("source" = \'schedule\' AND "schedule_id" IS NOT NULL) OR ("source" = \'operational\' AND "schedule_id" IS NULL)));',
    'CREATE INDEX IF NOT EXISTS "machine_exemptions_classroom_expires_idx" ON "machine_exemptions" ("classroom_id","expires_at");',
    'CREATE INDEX IF NOT EXISTS "machine_exemptions_machine_expires_idx" ON "machine_exemptions" ("machine_id","expires_at");',
    'DO $$ BEGIN\n' +
      '  ALTER TABLE "machine_exemptions" ADD CONSTRAINT "machine_exemptions_machine_id_machines_id_fk" FOREIGN KEY ("machine_id") REFERENCES "public"."machines"("id") ON DELETE cascade ON UPDATE no action;\n' +
      'EXCEPTION\n' +
      '  WHEN duplicate_object THEN NULL;\n' +
      'END $$;',
    'DO $$ BEGIN\n' +
      '  ALTER TABLE "machine_exemptions" ADD CONSTRAINT "machine_exemptions_classroom_id_classrooms_id_fk" FOREIGN KEY ("classroom_id") REFERENCES "public"."classrooms"("id") ON DELETE cascade ON UPDATE no action;\n' +
      'EXCEPTION\n' +
      '  WHEN duplicate_object THEN NULL;\n' +
      'END $$;',
    'DO $$ BEGIN\n' +
      '  ALTER TABLE "machine_exemptions" ADD CONSTRAINT "machine_exemptions_schedule_id_schedules_id_fk" FOREIGN KEY ("schedule_id") REFERENCES "public"."schedules"("id") ON DELETE cascade ON UPDATE no action;\n' +
      'EXCEPTION\n' +
      '  WHEN duplicate_object THEN NULL;\n' +
      'END $$;',
    'DO $$ BEGIN\n' +
      '  ALTER TABLE "machine_exemptions" ADD CONSTRAINT "machine_exemptions_created_by_users_id_fk" FOREIGN KEY ("created_by") REFERENCES "public"."users"("id") ON DELETE set null ON UPDATE no action;\n' +
      'EXCEPTION\n' +
      '  WHEN duplicate_object THEN NULL;\n' +
      'END $$;',
  ];

  for (const stmt of ensureMachineExemptions) {
    await db.execute(sql.raw(stmt));
  }
}

async function ensureMachinesSchema(): Promise<void> {
  await db.execute(
    sql.raw('ALTER TABLE "machines" ADD COLUMN IF NOT EXISTS "reported_hostname" varchar(255);')
  );
}

async function ensureHealthReportsSchema(): Promise<void> {
  const statements = [
    'ALTER TABLE "health_reports" ADD COLUMN IF NOT EXISTS "firewall_active" integer;',
    'ALTER TABLE "health_reports" ADD COLUMN IF NOT EXISTS "whitelist_age_hours" integer;',
    'ALTER TABLE "health_reports" ADD COLUMN IF NOT EXISTS "captive_portal_mode" integer;',
    'ALTER TABLE "health_reports" ADD COLUMN IF NOT EXISTS "reason_codes" text[];',
  ];

  for (const stmt of statements) {
    await db.execute(sql.raw(stmt));
  }
}

async function ensureClassroomsSchema(): Promise<void> {
  await db.execute(
    sql.raw(
      'ALTER TABLE "classrooms" ADD COLUMN IF NOT EXISTS "captive_portal_domains" text[] DEFAULT \'{}\'::text[] NOT NULL;'
    )
  );
}

async function ensureEmailVerificationSchema(): Promise<void> {
  const statements = [
    'DO $$ BEGIN\n' +
      '  CREATE TABLE IF NOT EXISTS "email_verification_tokens" (\n' +
      '    "id" varchar(50) PRIMARY KEY NOT NULL,\n' +
      '    "user_id" varchar(50) NOT NULL,\n' +
      '    "token_hash" varchar(255) NOT NULL,\n' +
      '    "expires_at" timestamp with time zone NOT NULL,\n' +
      '    "created_at" timestamp with time zone DEFAULT now()\n' +
      '  );\n' +
      'EXCEPTION\n' +
      '  WHEN duplicate_table OR unique_violation THEN NULL;\n' +
      'END $$;',
    'DO $$ BEGIN\n' +
      '  ALTER TABLE "email_verification_tokens" ADD CONSTRAINT "email_verification_tokens_user_id_users_id_fk" FOREIGN KEY ("user_id") REFERENCES "public"."users"("id") ON DELETE cascade ON UPDATE no action;\n' +
      'EXCEPTION\n' +
      '  WHEN duplicate_object THEN NULL;\n' +
      'END $$;',
  ];

  for (const stmt of statements) {
    await db.execute(sql.raw(stmt));
  }
}

async function ensureWindowsOfflineInstallerSchema(): Promise<void> {
  await db.execute(
    sql.raw(
      'CREATE TABLE IF NOT EXISTS "windows_offline_download_refs" (\n' +
        '  "id" uuid PRIMARY KEY DEFAULT gen_random_uuid() NOT NULL,\n' +
        '  "classroom_id" varchar(50) NOT NULL,\n' +
        '  "classroom_name" varchar(255) NOT NULL,\n' +
        '  "created_by" varchar(50),\n' +
        '  "reference_hash" varchar(64) NOT NULL UNIQUE,\n' +
        '  "artifact_file_name" varchar(255) NOT NULL,\n' +
        '  "artifact_storage_file_name" varchar(255) NOT NULL,\n' +
        '  "artifact_sha256" varchar(64) NOT NULL,\n' +
        '  "artifact_size" bigint NOT NULL,\n' +
        '  "max_attempts" integer NOT NULL,\n' +
        '  "used_attempts" integer DEFAULT 0 NOT NULL,\n' +
        '  "active_transfers" integer DEFAULT 0 NOT NULL,\n' +
        '  "expires_at" timestamp with time zone NOT NULL,\n' +
        '  "consumed_at" timestamp with time zone,\n' +
        '  "created_at" timestamp with time zone DEFAULT now() NOT NULL\n' +
        ');'
    )
  );
  await db.execute(
    sql.raw(
      'ALTER TABLE "windows_offline_download_refs" ADD COLUMN IF NOT EXISTS "active_transfers" integer DEFAULT 0 NOT NULL;'
    )
  );
  await db.execute(
    sql.raw(
      'ALTER TABLE "windows_offline_download_refs" ADD COLUMN IF NOT EXISTS "artifact_storage_file_name" varchar(255);'
    )
  );
  await db.execute(
    sql.raw(
      'UPDATE "windows_offline_download_refs" SET "artifact_storage_file_name" = left("reference_hash", 32) || \'.exe\' WHERE "artifact_storage_file_name" IS NULL;'
    )
  );
  await db.execute(
    sql.raw(
      'ALTER TABLE "windows_offline_download_refs" ALTER COLUMN "artifact_storage_file_name" SET NOT NULL;'
    )
  );
  await db.execute(
    sql.raw(
      'CREATE TABLE IF NOT EXISTS "windows_offline_download_transfer_leases" (\n' +
        '  "id" uuid PRIMARY KEY DEFAULT gen_random_uuid() NOT NULL,\n' +
        '  "download_ref_id" uuid NOT NULL,\n' +
        '  "expires_at" timestamp with time zone NOT NULL,\n' +
        '  "created_at" timestamp with time zone DEFAULT now() NOT NULL\n' +
        ');'
    )
  );
  await db.execute(
    sql.raw(
      'CREATE INDEX IF NOT EXISTS "windows_offline_transfer_leases_ref_idx" ON "windows_offline_download_transfer_leases" ("download_ref_id");'
    )
  );
  await db.execute(
    sql.raw(
      'CREATE INDEX IF NOT EXISTS "windows_offline_transfer_leases_expires_idx" ON "windows_offline_download_transfer_leases" ("expires_at");'
    )
  );
  await db.execute(
    sql.raw(
      'DO $$ BEGIN\n' +
        '  ALTER TABLE "windows_offline_download_transfer_leases" ADD CONSTRAINT "windows_offline_download_transfer_leases_download_ref_id_windows_offline_download_refs_id_fk" FOREIGN KEY ("download_ref_id") REFERENCES "public"."windows_offline_download_refs"("id") ON DELETE cascade ON UPDATE no action;\n' +
        'EXCEPTION\n' +
        '  WHEN duplicate_object THEN NULL;\n' +
        'END $$;'
    )
  );
  await db.execute(
    sql.raw(
      'CREATE INDEX IF NOT EXISTS "windows_offline_download_refs_expires_idx" ON "windows_offline_download_refs" ("expires_at");'
    )
  );
  await db.execute(
    sql.raw(
      'CREATE INDEX IF NOT EXISTS "windows_offline_download_refs_classroom_idx" ON "windows_offline_download_refs" ("classroom_id", "created_at");'
    )
  );
}

async function ensureGroupForeignKeyConstraints(): Promise<void> {
  const statements = [
    'ALTER TABLE "classrooms" DROP CONSTRAINT IF EXISTS "classrooms_default_group_id_whitelist_groups_id_fk";',
    'DO $$ BEGIN\n' +
      '  ALTER TABLE "classrooms" ADD CONSTRAINT "classrooms_default_group_id_whitelist_groups_id_fk" FOREIGN KEY ("default_group_id") REFERENCES "public"."whitelist_groups"("id") ON DELETE set null ON UPDATE no action;\n' +
      'EXCEPTION\n' +
      '  WHEN duplicate_object THEN NULL;\n' +
      'END $$;',
    'ALTER TABLE "classrooms" DROP CONSTRAINT IF EXISTS "classrooms_active_group_id_whitelist_groups_id_fk";',
    'DO $$ BEGIN\n' +
      '  ALTER TABLE "classrooms" ADD CONSTRAINT "classrooms_active_group_id_whitelist_groups_id_fk" FOREIGN KEY ("active_group_id") REFERENCES "public"."whitelist_groups"("id") ON DELETE set null ON UPDATE no action;\n' +
      'EXCEPTION\n' +
      '  WHEN duplicate_object THEN NULL;\n' +
      'END $$;',
    'ALTER TABLE "requests" DROP CONSTRAINT IF EXISTS "requests_group_id_whitelist_groups_id_fk";',
    'DO $$ BEGIN\n' +
      '  ALTER TABLE "requests" ADD CONSTRAINT "requests_group_id_whitelist_groups_id_fk" FOREIGN KEY ("group_id") REFERENCES "public"."whitelist_groups"("id") ON DELETE cascade ON UPDATE no action;\n' +
      'EXCEPTION\n' +
      '  WHEN duplicate_object THEN NULL;\n' +
      'END $$;',
    'ALTER TABLE "schedules" DROP CONSTRAINT IF EXISTS "schedules_group_id_whitelist_groups_id_fk";',
    'DO $$ BEGIN\n' +
      '  ALTER TABLE "schedules" ADD CONSTRAINT "schedules_group_id_whitelist_groups_id_fk" FOREIGN KEY ("group_id") REFERENCES "public"."whitelist_groups"("id") ON DELETE cascade ON UPDATE no action;\n' +
      'EXCEPTION\n' +
      '  WHEN duplicate_object THEN NULL;\n' +
      'END $$;',
  ];

  for (const stmt of statements) {
    await db.execute(sql.raw(stmt));
  }
}

async function ensureUserFavoriteClassroomsSchema(): Promise<void> {
  const migration = readFileSync(
    new URL('../../drizzle/0029_user_favorite_classrooms.sql', import.meta.url),
    'utf-8'
  );
  for (const stmt of migration.split('--> statement-breakpoint')) {
    if (stmt.trim()) {
      await db.execute(sql.raw(stmt));
    }
  }
}

async function ensureMachineDecommissionSchema(): Promise<void> {
  const migration = readFileSync(
    new URL('../../drizzle/0030_machine_decommission.sql', import.meta.url),
    'utf-8'
  );
  for (const stmt of migration.split('--> statement-breakpoint')) {
    if (stmt.trim()) {
      await db.execute(sql.raw(stmt));
    }
  }
}

async function ensureRoleGroupsSchema(): Promise<void> {
  const migration = readFileSync(
    new URL('../../drizzle/0032_role_groups.sql', import.meta.url),
    'utf-8'
  );
  for (const stmt of migration.split('--> statement-breakpoint')) {
    if (stmt.trim()) {
      await db.execute(sql.raw(stmt));
    }
  }
}

async function ensureClassroomEnrollmentPinsSchema(): Promise<void> {
  const migration = readFileSync(
    new URL('../../drizzle/0033_naive_donald_blake.sql', import.meta.url),
    'utf-8'
  );
  for (const stmt of migration.split('--> statement-breakpoint')) {
    if (stmt.trim()) {
      await db.execute(sql.raw(stmt));
    }
  }
}

async function ensurePushSubscriptionScopeSchema(): Promise<void> {
  const migration = readFileSync(
    new URL('../../drizzle/0034_push_subscription_scope.sql', import.meta.url),
    'utf-8'
  );
  for (const stmt of migration.split('--> statement-breakpoint')) {
    if (stmt.trim()) {
      await db.execute(sql.raw(stmt));
    }
  }
}

async function ensureClassroomAppsSchema(): Promise<void> {
  const migration = readFileSync(
    new URL('../../drizzle/0035_third_vargas.sql', import.meta.url),
    'utf-8'
  );
  for (const rawStatement of migration.split('--> statement-breakpoint')) {
    const stmt = rawStatement.trim();
    if (!stmt) {
      continue;
    }
    if (stmt.startsWith('CREATE TABLE ')) {
      await db.execute(sql.raw(stmt.replace('CREATE TABLE ', 'CREATE TABLE IF NOT EXISTS ')));
    } else if (stmt.startsWith('CREATE UNIQUE INDEX ')) {
      await db.execute(
        sql.raw(stmt.replace('CREATE UNIQUE INDEX ', 'CREATE UNIQUE INDEX IF NOT EXISTS '))
      );
    } else if (stmt.startsWith('CREATE INDEX ')) {
      await db.execute(sql.raw(stmt.replace('CREATE INDEX ', 'CREATE INDEX IF NOT EXISTS ')));
    } else if (stmt.startsWith('ALTER TABLE ')) {
      await db.execute(
        sql.raw(
          `DO $$ BEGIN ${stmt.replace(/;?$/, ';')} EXCEPTION WHEN duplicate_object THEN NULL; END $$;`
        )
      );
    } else {
      await db.execute(sql.raw(stmt));
    }
  }
}

export async function ensureTestSchema(): Promise<void> {
  await ensureClassroomsSchema();
  await ensureSchedulesOneOffSchema();
  await ensureMachineExemptionsSchema();
  await ensureMachinesSchema();
  await ensureHealthReportsSchema();
  await ensureEmailVerificationSchema();
  await ensureWindowsOfflineInstallerSchema();
  await ensureUserFavoriteClassroomsSchema();
  await ensureMachineDecommissionSchema();
  await ensureRoleGroupsSchema();
  await ensureClassroomEnrollmentPinsSchema();
  await ensurePushSubscriptionScopeSchema();
  await ensureClassroomAppsSchema();
  await ensureGroupForeignKeyConstraints();
  await seedBaselineWhitelistGroups();
}

export async function ensureCanonicalGroupForeignKeys(): Promise<void> {
  await ensureGroupForeignKeyConstraints();
}
