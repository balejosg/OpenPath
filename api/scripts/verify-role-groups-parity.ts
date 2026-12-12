#!/usr/bin/env tsx
/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 *
 * Verifies parity between roles.group_ids and role_groups.
 * Pass --repair to idempotently reconcile role_groups and clean orphaned/blank/duplicate entries.
 */

import 'dotenv/config';
import { drizzle } from 'drizzle-orm/node-postgres';
import pg from 'pg';
import * as schema from '../src/db/schema.js';
import type { DbExecutor } from '../src/db/index.js';

const { Pool } = pg;

function createPool(): pg.Pool {
  if (process.env.DATABASE_URL) {
    return new Pool({ connectionString: process.env.DATABASE_URL });
  }
  return new Pool({
    host: process.env.DB_HOST ?? 'localhost',
    port: parseInt(process.env.DB_PORT ?? '5432', 10),
    database: process.env.DB_NAME ?? 'openpath',
    user: process.env.DB_USER ?? 'openpath',
    password: process.env.DB_PASSWORD ?? 'openpath_dev',
  });
}

async function main(): Promise<void> {
  if (!process.env.JWT_SECRET && !process.env.NODE_ENV) {
    process.env.NODE_ENV = 'test';
  }

  const { reconcileRoleGroupsFromArray, verifyRoleGroupsParity } =
    await import('../src/lib/role-groups-parity.js');

  const repair = process.argv.includes('--repair');
  const pool = createPool();
  const scriptDb = drizzle(pool, { schema }) as unknown as DbExecutor;

  try {
    if (repair) {
      const result = await reconcileRoleGroupsFromArray(scriptDb);
      console.log(
        JSON.stringify(
          {
            mode: 'repair',
            repairedRoles: result.repairedRoles,
            insertedRows: result.insertedRows,
            removedRows: result.removedRows,
            cleanedArrayRoles: result.cleanedArrayRoles,
            after: result.after,
          },
          null,
          2
        )
      );
      process.exitCode = result.after.ok ? 0 : 1;
      return;
    }

    const report = await verifyRoleGroupsParity(scriptDb);
    console.log(JSON.stringify({ mode: 'verify', ...report }, null, 2));
    process.exitCode = report.ok ? 0 : 1;
  } finally {
    await pool.end();
  }
}

main().catch((error: unknown) => {
  console.error('Role groups parity check failed:', error);
  process.exit(1);
});
