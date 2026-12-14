import type { PgDatabase, PgQueryResultHKT } from 'drizzle-orm/pg-core';

export type DbExecutor = Pick<
  PgDatabase<PgQueryResultHKT, Record<string, unknown>>,
  'select' | 'insert' | 'update' | 'delete' | 'execute'
>;
