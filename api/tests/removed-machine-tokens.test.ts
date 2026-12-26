/**
 * Removed machine tokens against a real database: existing rows survive the
 * migration untouched, and only administrator removals are recorded.
 */
import assert from 'node:assert/strict';
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import pg from 'pg';

const MIGRATION = { idx: 38, file: '0038_careful_ravenous.sql' };
const drizzleDirectory = fileURLToPath(new URL('../drizzle', import.meta.url));

const connection = {
  host: process.env.DB_HOST ?? 'localhost',
  port: Number.parseInt(process.env.DB_PORT ?? '5432', 10),
  user: process.env.DB_USER ?? 'openpath',
  password: process.env.DB_PASSWORD ?? 'openpath_dev',
};
const adminUrl = process.env.DATABASE_URL;
const adminDatabase = process.env.DB_NAME ?? 'openpath';
const databaseName = `openpath_removed_tokens_${process.pid.toString()}`;

async function runAsAdmin(statement: string): Promise<void> {
  const client = new pg.Client(
    adminUrl ? { connectionString: adminUrl } : { ...connection, database: adminDatabase }
  );
  await client.connect();
  try {
    await client.query(statement);
  } finally {
    await client.end();
  }
}

await runAsAdmin(`CREATE DATABASE ${databaseName}`);

process.env.NODE_ENV = 'test';
process.env.JWT_SECRET = 'test-jwt-secret';
process.env.DB_NAME = databaseName;
const databaseUrl = new URL(adminUrl ?? 'postgresql://localhost');
if (!adminUrl) {
  databaseUrl.hostname = connection.host;
  databaseUrl.port = connection.port.toString();
  databaseUrl.username = connection.user;
  databaseUrl.password = connection.password;
}
databaseUrl.pathname = `/${databaseName}`;
process.env.DATABASE_URL = databaseUrl.toString();

const { migrate } = await import('drizzle-orm/node-postgres/migrator');
const { eq, sql } = await import('drizzle-orm');
const { removeMachines } = await import('@openpath/domain-db/removed-machine-tokens');
const { closeConnection, db, machines, removedMachineTokens } = await import('../src/db/index.js');
const { ensureWhitelistGroup } = await import('./fixtures.js');
const { hashMachineToken } = await import('../src/lib/machine-download-token.js');
const classroomStorage = await import('../src/lib/classroom-storage.js');
const { resolveMachineClientConfig, resolveMachineWhitelist } =
  await import('../src/services/machine-policy.service.js');
const { config, setConfigForTests } = await import('../src/config.js');

/**
 * Every migration but this one. Later ones are applied too, because the current
 * code reads their columns.
 */
async function migrateWithout(excluded: number): Promise<void> {
  const folder = mkdtempSync(path.join(tmpdir(), 'migrations-'));
  try {
    cpSync(drizzleDirectory, folder, { recursive: true });
    const journalPath = path.join(folder, 'meta', '_journal.json');
    const journal = JSON.parse(readFileSync(journalPath, 'utf8')) as {
      entries: { idx: number }[];
    };
    journal.entries = journal.entries.filter((entry) => entry.idx !== excluded);
    writeFileSync(journalPath, JSON.stringify(journal));
    await migrate(db, { migrationsFolder: folder });
  } finally {
    rmSync(folder, { recursive: true, force: true });
  }
}

let sequence = 0;

async function createClassroom(): Promise<string> {
  sequence += 1;
  await ensureWhitelistGroup('removed-tokens-group');
  const classroom = await classroomStorage.createClassroom({
    name: `removed-tokens-${sequence.toString()}`,
    displayName: 'Removed tokens',
    defaultGroupId: 'removed-tokens-group',
  });
  return classroom.id;
}

async function createMachine(
  classroomId: string,
  { withToken = true }: { withToken?: boolean } = {}
): Promise<{ id: string; hostname: string; token: string }> {
  sequence += 1;
  const hostname = `removed-pc-${sequence.toString()}`;
  const machine = await classroomStorage.registerMachine({ hostname, classroomId });
  const token = `removed-token-${sequence.toString()}`;
  if (withToken) {
    await classroomStorage.setMachineDownloadTokenHash(machine.id, hashMachineToken(token));
  }
  return { id: machine.id, hostname, token };
}

async function recordedHashes(): Promise<string[]> {
  const rows = await db.select().from(removedMachineTokens);
  return rows.map((row) => row.tokenHash).sort();
}

function hashes(...tokens: string[]): string[] {
  return tokens.map(hashMachineToken).sort();
}

await describe('removed machine tokens', async () => {
  before(async () => {
    await migrateWithout(MIGRATION.idx);
  });

  after(async () => {
    await closeConnection();
    await runAsAdmin(`DROP DATABASE ${databaseName} WITH (FORCE)`);
  });

  await test('existing machines answer the same after the migration', async () => {
    const classroomId = await createClassroom();
    const enrolled = await createMachine(classroomId);
    const withoutToken = await createMachine(classroomId, { withToken: false });
    const leaving = await createMachine(classroomId);
    await classroomStorage.requestMachineDecommission(leaving.id, classroomId, 'legacy_admin');

    const capture = async (): Promise<unknown> => {
      const whitelists = [];
      for (const token of [enrolled.token, leaving.token, 'never-issued']) {
        whitelists.push(
          await resolveMachineWhitelist(token, new Date('2026-04-14T12:00:00Z'), undefined)
        );
      }
      const configs = [];
      for (const { id } of [enrolled, withoutToken, leaving]) {
        const machine = await classroomStorage.getMachineById(id);
        assert.ok(machine);
        configs.push(await resolveMachineClientConfig(machine));
      }
      return { whitelists, configs };
    };

    const beforeMigration = await capture();
    await db.execute(sql.raw(readFileSync(path.join(drizzleDirectory, MIGRATION.file), 'utf8')));

    assert.deepEqual(await capture(), beforeMigration);
    assert.deepEqual(await recordedHashes(), []);

    // Rejection changes nothing for them either: only the stranger is refused.
    const observed = config;
    setConfigForTests({ ...observed, machineUnknownTokenMode: 'reject' });
    try {
      const rejecting = (await capture()) as { whitelists: unknown[]; configs: unknown[] };
      const expected = beforeMigration as typeof rejecting;
      assert.deepEqual(rejecting.configs, expected.configs);
      assert.deepEqual(rejecting.whitelists.slice(0, 2), expected.whitelists.slice(0, 2));
      assert.deepEqual(rejecting.whitelists[2], { kind: 'rejected' });
    } finally {
      setConfigForTests(observed);
    }
  });

  await test('every administrator removal records the hashes it deletes', async () => {
    const classroomId = await createClassroom();
    const byHostname = await createMachine(classroomId);
    const inClassroom = await createMachine(classroomId);
    await createMachine(classroomId, { withToken: false });

    assert.equal(await classroomStorage.deleteMachine(byHostname.hostname), true);
    assert.equal(await classroomStorage.deleteMachine(byHostname.hostname), false);
    assert.equal(
      await classroomStorage.deleteMachineInClassroom(inClassroom.id, 'other-classroom'),
      false
    );
    assert.equal(
      await classroomStorage.deleteMachineInClassroom(inClassroom.id, classroomId),
      true
    );
    assert.equal(await classroomStorage.removeMachinesByClassroom(classroomId), 1);
    assert.deepEqual(await recordedHashes(), hashes(byHostname.token, inClassroom.token));

    const forgotten = await createMachine(classroomId);
    const unenrolled = await createMachine(classroomId, { withToken: false });
    const result = await classroomStorage.forgetClassroomMachines(classroomId);
    assert.equal(result.removed, 2);
    assert.deepEqual(result.hostnames.sort(), [forgotten.hostname, unenrolled.hostname].sort());
    assert.deepEqual(
      await recordedHashes(),
      hashes(byHostname.token, inClassroom.token, forgotten.token)
    );
  });

  await test('a hash already recorded is not an error', async () => {
    const classroomId = await createClassroom();
    const machine = await createMachine(classroomId);
    await db.insert(removedMachineTokens).values({ tokenHash: hashMachineToken(machine.token) });

    assert.equal(await classroomStorage.deleteMachine(machine.hostname), true);
  });

  await test('removal and record roll back with the surrounding transaction', async () => {
    const classroomId = await createClassroom();
    const machine = await createMachine(classroomId);
    const recorded = await recordedHashes();

    await assert.rejects(
      db.transaction(async (tx) => {
        assert.equal((await removeMachines(tx, eq(machines.id, machine.id))).length, 1);
        throw new Error('abort');
      }),
      /abort/
    );

    assert.ok(await classroomStorage.getMachineById(machine.id));
    assert.deepEqual(await recordedHashes(), recorded);
  });

  await test('a failed record keeps the machine', async () => {
    const classroomId = await createClassroom();
    const machine = await createMachine(classroomId);
    await db.execute(sql`ALTER TABLE removed_machine_tokens RENAME TO removed_machine_tokens_off`);

    try {
      await assert.rejects(classroomStorage.deleteMachine(machine.hostname));
      assert.ok(await classroomStorage.getMachineById(machine.id));
    } finally {
      await db.execute(
        sql`ALTER TABLE removed_machine_tokens_off RENAME TO removed_machine_tokens`
      );
    }
  });

  await test('a completed decommission and a replaced token are not recorded', async () => {
    const classroomId = await createClassroom();
    const recorded = await recordedHashes();
    const leaving = await createMachine(classroomId);
    const requested = await classroomStorage.requestMachineDecommission(
      leaving.id,
      classroomId,
      'legacy_admin'
    );
    assert.ok(typeof requested === 'object');

    assert.equal(
      await classroomStorage.acknowledgeMachineDecommission(leaving.id, {
        commandId: requested.commandId,
        phase: 'completed',
      }),
      'ok'
    );
    const reenrolled = await createMachine(classroomId);
    await classroomStorage.setMachineDownloadTokenHash(
      reenrolled.id,
      hashMachineToken('replacement-token')
    );

    assert.equal(await classroomStorage.getMachineById(leaving.id), null);
    assert.deepEqual(await recordedHashes(), recorded);
  });
});
