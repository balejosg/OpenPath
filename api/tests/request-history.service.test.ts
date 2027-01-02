import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { after, before, describe, test } from 'node:test';
import { and, asc, eq, inArray } from 'drizzle-orm';

import {
  classrooms,
  db,
  requests,
  users,
  whitelistGroups,
  whitelistRules,
} from '../src/db/index.js';
import { generateAccessToken } from '../src/lib/auth-tokens.js';
import type { JWTPayload } from '../src/lib/auth.js';
import * as requestService from '../src/services/request.service.js';
import { defaultWhitelistRuleCommandDependencies } from '../src/services/whitelist-rule-command.service.js';
import { ensureWhitelistGroup } from './fixtures.js';
import { parseTRPC, registerRequestApiLifecycle, trpcMutate } from './request-api-test-harness.js';

registerRequestApiLifecycle();

const HOUR_MS = 3_600_000;

const groupIds: string[] = [];
const classroomIds: string[] = [];
const published: string[] = [];
const originalPublish = defaultWhitelistRuleCommandDependencies.publishWhitelistChanged;

function shortId(): string {
  return randomUUID().slice(0, 12);
}

function randomHost(): string {
  return `h-${shortId()}.d-${shortId()}.example.test`;
}

function teacherOf(groupId: string): JWTPayload {
  return {
    sub: `teacher-${groupId}`,
    email: `${groupId}@example.test`,
    name: 'History Teacher',
    roles: [{ role: 'teacher', groupIds: [groupId] }],
    type: 'access',
  };
}

async function createGroup(): Promise<{ groupId: string; teacher: JWTPayload }> {
  const groupId = `group-${shortId()}`;
  await ensureWhitelistGroup(groupId);
  groupIds.push(groupId);
  return { groupId, teacher: teacherOf(groupId) };
}

async function createClassroom(): Promise<string> {
  const id = `classroom-${shortId()}`;
  await db.insert(classrooms).values({ id, name: id, displayName: 'History room' });
  classroomIds.push(id);
  return id;
}

/** Rows exactly as earlier releases left them, written without going through the services. */
async function seedRequest(
  groupId: string,
  domain: string,
  status: 'pending' | 'approved' | 'rejected' = 'approved'
): Promise<string> {
  const id = `req_${shortId()}`;
  await db.insert(requests).values({
    id,
    domain,
    reason: 'Seeded',
    requesterEmail: 'student@example.test',
    groupId,
    status,
    ...(status === 'pending'
      ? {}
      : { resolvedAt: new Date(), resolvedBy: 'Old reviewer', resolutionNote: 'Added to group' }),
  });
  return id;
}

async function seedRule(
  groupId: string,
  value: string,
  overrides: Partial<typeof whitelistRules.$inferInsert> = {}
): Promise<void> {
  await db
    .insert(whitelistRules)
    .values({ id: randomUUID(), groupId, type: 'whitelist', value, ...overrides });
}

async function rulesOf(groupId: string): Promise<(typeof whitelistRules.$inferSelect)[]> {
  return db
    .select()
    .from(whitelistRules)
    .where(eq(whitelistRules.groupId, groupId))
    .orderBy(asc(whitelistRules.type), asc(whitelistRules.value));
}

async function ruleOf(
  groupId: string,
  value: string
): Promise<typeof whitelistRules.$inferSelect | undefined> {
  const [row] = await db
    .select()
    .from(whitelistRules)
    .where(and(eq(whitelistRules.groupId, groupId), eq(whitelistRules.value, value)));
  return row;
}

async function accessOf(
  requestId: string,
  user: JWTPayload
): Promise<NonNullable<Awaited<ReturnType<typeof requestService.listRequests>>[number]['access']>> {
  const listed = await requestService.listRequests(null, user);
  const access = listed.find((request) => request.id === requestId)?.access;
  assert.ok(access, `no access reported for ${requestId}`);
  return access;
}

async function statusOf(
  requestId: string
): Promise<{ status: string | null; note: string | null }> {
  const [row] = await db
    .select({ status: requests.status, note: requests.resolutionNote })
    .from(requests)
    .where(eq(requests.id, requestId));
  assert.ok(row);
  return row;
}

async function updatedAtOf(groupId: string): Promise<number> {
  const [row] = await db.select().from(whitelistGroups).where(eq(whitelistGroups.id, groupId));
  return row?.updatedAt?.getTime() ?? 0;
}

void describe('reviewed request actions', () => {
  before(() => {
    defaultWhitelistRuleCommandDependencies.publishWhitelistChanged = (groupId): void => {
      published.push(groupId);
    };
  });

  after(async () => {
    defaultWhitelistRuleCommandDependencies.publishWhitelistChanged = originalPublish;
    if (groupIds.length > 0) {
      await db.delete(requests).where(inArray(requests.groupId, groupIds));
      await db.delete(whitelistRules).where(inArray(whitelistRules.groupId, groupIds));
      await db.delete(whitelistGroups).where(inArray(whitelistGroups.id, groupIds));
    }
    if (classroomIds.length > 0) {
      await db.delete(classrooms).where(inArray(classrooms.id, classroomIds));
    }
  });

  void test('an old approval whose temporary rule is gone shows no access', async () => {
    const { groupId, teacher } = await createGroup();
    const id = await seedRequest(groupId, randomHost());
    const pendingId = await seedRequest(groupId, randomHost(), 'pending');

    const listed = await requestService.listRequests(null, teacher);
    assert.deepEqual(listed.find((request) => request.id === id)?.access, {
      state: 'none',
      rules: [],
      expiresAt: null,
      untilClassEnds: false,
    });
    const pending = listed.find((request) => request.id === pendingId);
    assert.equal(pending?.access, undefined);
    assert.ok(pending?.blockCause);
    assert.equal(listed.find((request) => request.id === id)?.blockCause, undefined);
    assert.equal(listed.find((request) => request.id === id)?.classDurationAvailable, false);

    const single = await requestService.getRequest(id, teacher);
    assert.equal(single.ok, true);
    assert.equal(single.data.access?.state, 'none');

    const revoked = await requestService.revokeRequest(id, teacher, 'remove_rules');
    assert.deepEqual(revoked, {
      ok: false,
      error: {
        code: 'CONFLICT',
        message: 'The domain is no longer allowed',
        reason: 'access_no_longer_allowed',
      },
    });
  });

  void test('allow grants again what a reviewed request asked for', async () => {
    const { groupId, teacher } = await createGroup();
    for (const status of ['approved', 'rejected'] as const) {
      const host = randomHost();
      const id = await seedRequest(groupId, host, status);

      const allowed = await requestService.allowRequest(id, teacher, {
        scope: 'host',
        unblock: false,
        duration: '1h',
      });

      assert.equal(allowed.ok, true);
      assert.equal(allowed.data.status, 'approved');
      assert.match(allowed.data.resolutionNote, /Temporary until \d{2}:\d{2}$/);
      assert.ok((await ruleOf(groupId, host))?.expiresAt);
      assert.equal((await accessOf(id, teacher)).state, 'allowed');
    }

    const pendingId = await seedRequest(groupId, randomHost(), 'pending');
    assert.deepEqual(
      await requestService.allowRequest(pendingId, teacher, {
        scope: 'host',
        unblock: false,
        duration: 'permanent',
      }),
      {
        ok: false,
        error: {
          code: 'BAD_REQUEST',
          message: 'Request is still pending',
          reason: 'request_still_pending',
        },
      }
    );
  });

  void test('approve still refuses a reviewed request', async () => {
    const { groupId, teacher } = await createGroup();
    const id = await seedRequest(groupId, randomHost(), 'rejected');

    assert.deepEqual(
      await requestService.approveRequest(id, undefined, teacher, {
        scope: 'host',
        unblock: false,
        duration: 'permanent',
      }),
      {
        ok: false,
        error: {
          code: 'BAD_REQUEST',
          message: 'Request is already rejected',
          reason: 'request_not_pending',
        },
      }
    );
  });

  void test('revoke and restore keep a temporary class rule as it was', async () => {
    const { groupId, teacher } = await createGroup();
    const classroomId = await createClassroom();
    const host = randomHost();
    const expiresAt = new Date(Date.now() + HOUR_MS);
    await seedRule(groupId, host, {
      comment: 'for the lab',
      expiresAt,
      boundClassroomId: classroomId,
      boundGroupSource: 'manual',
      restoreDisabled: true,
    });
    const id = await seedRequest(groupId, host);
    assert.equal((await accessOf(id, teacher)).untilClassEnds, true);

    published.length = 0;
    const before = await updatedAtOf(groupId);
    const revoked = await requestService.revokeRequest(id, teacher, 'remove_rules');
    assert.equal(revoked.ok, true);
    // It was disabled before the approval, so it goes back to that instead of disappearing.
    const disabled = await ruleOf(groupId, host);
    assert.equal(disabled?.enabled, 0);
    assert.equal(disabled.expiresAt, null);
    assert.equal(disabled.comment, 'for the lab');
    assert.equal((await statusOf(id)).status, 'rejected');
    assert.equal((await accessOf(id, teacher)).state, 'none');
    assert.deepEqual(published, [groupId]);
    assert.ok((await updatedAtOf(groupId)) > before);

    const restored = await requestService.restoreRequest(id, teacher, revoked.data.undo);
    assert.deepEqual(restored, { ok: true, data: { restored: true } });
    const rule = await ruleOf(groupId, host);
    assert.equal(rule?.expiresAt?.getTime(), expiresAt.getTime());
    assert.equal(rule.enabled, 1);
    assert.equal(rule.boundClassroomId, classroomId);
    assert.equal(rule.boundGroupSource, 'manual');
    assert.equal(rule.comment, 'for the lab');
    assert.equal(rule.restoreDisabled, true);
    assert.deepEqual(await statusOf(id), { status: 'approved', note: 'Access restored' });
    assert.deepEqual(published, [groupId, groupId]);

    const again = await requestService.restoreRequest(id, teacher, revoked.data.undo);
    assert.deepEqual(again, { ok: true, data: { restored: false } });
    assert.equal(published.length, 2);
  });

  void test('restore refuses a classroom that does not exist', async () => {
    const { groupId, teacher } = await createGroup();
    const host = randomHost();
    const id = await seedRequest(groupId, host, 'rejected');

    assert.deepEqual(
      await requestService.restoreRequest(id, teacher, {
        removedRules: [
          {
            value: host,
            comment: null,
            expiresAt: new Date(Date.now() + HOUR_MS).toISOString(),
            boundClassroomId: `classroom-${shortId()}`,
            boundGroupSource: 'manual',
            restoreDisabled: false,
          },
        ],
        blockedHost: null,
        blockWasDisabled: false,
      }),
      {
        ok: false,
        error: {
          code: 'BAD_REQUEST',
          message: 'Classroom does not exist',
          reason: 'classroom_not_found',
        },
      }
    );
    assert.deepEqual(await rulesOf(groupId), []);
  });

  void test('block_host closes only that host and can be undone', async () => {
    const { groupId, teacher } = await createGroup();
    const base = `d-${shortId()}.example.test`;
    await seedRule(groupId, base);
    const closed = await seedRequest(groupId, `a.${base}`);
    const sibling = await seedRequest(groupId, `b.${base}`);

    const revoked = await requestService.revokeRequest(closed, teacher, 'block_host');
    assert.equal(revoked.ok, true);
    assert.deepEqual(revoked.data.undo, {
      removedRules: [],
      blockedHost: `a.${base}`,
      blockWasDisabled: false,
    });
    assert.equal((await accessOf(closed, teacher)).state, 'blocked');
    assert.equal((await accessOf(sibling, teacher)).state, 'allowed');
    assert.ok(await ruleOf(groupId, base));

    const restored = await requestService.restoreRequest(closed, teacher, revoked.data.undo);
    assert.deepEqual(restored, { ok: true, data: { restored: true } });
    assert.equal((await accessOf(closed, teacher)).state, 'allowed');
    assert.equal(await ruleOf(groupId, `a.${base}`), undefined);
  });

  void test('undoing block_host leaves a blocking rule that was disabled as it was', async () => {
    const { groupId, teacher } = await createGroup();
    const host = randomHost();
    await seedRule(groupId, host);
    await seedRule(groupId, host, {
      type: 'blocked_subdomain',
      enabled: 0,
      comment: 'only during exams',
    });
    const before = await rulesOf(groupId);
    const id = await seedRequest(groupId, host);

    const revoked = await requestService.revokeRequest(id, teacher, 'block_host');
    assert.equal(revoked.ok, true);
    assert.equal((await accessOf(id, teacher)).state, 'blocked');

    const restored = await requestService.restoreRequest(id, teacher, revoked.data.undo);
    assert.deepEqual(restored, { ok: true, data: { restored: true } });
    assert.equal((await accessOf(id, teacher)).state, 'allowed');
    assert.deepEqual(await rulesOf(groupId), before);
  });

  void test('removing a broad rule changes the access of a sibling request', async () => {
    const { groupId, teacher } = await createGroup();
    const base = `d-${shortId()}.example.test`;
    await seedRule(groupId, base);
    const first = await seedRequest(groupId, `a.${base}`);
    const sibling = await seedRequest(groupId, `b.${base}`);
    assert.deepEqual((await accessOf(sibling, teacher)).rules, [base]);

    const revoked = await requestService.revokeRequest(first, teacher, 'remove_rules');
    assert.equal(revoked.ok, true);

    assert.equal((await accessOf(sibling, teacher)).state, 'none');
    assert.equal((await statusOf(sibling)).status, 'approved');
  });

  void test('the duration of an access goes both ways', async () => {
    const { groupId, teacher } = await createGroup();
    const host = randomHost();
    await seedRule(groupId, host);
    const id = await seedRequest(groupId, host);

    published.length = 0;
    const temporary = await requestService.setRequestDuration(id, teacher, '2h');
    assert.equal(temporary.ok, true);
    assert.match(temporary.data.resolutionNote, /^Temporary until \d{2}:\d{2}$/);
    const delta = ((await ruleOf(groupId, host))?.expiresAt?.getTime() ?? 0) - Date.now();
    assert.ok(delta > 1.9 * HOUR_MS && delta <= 2 * HOUR_MS);
    assert.ok((await accessOf(id, teacher)).expiresAt);

    const permanent = await requestService.setRequestDuration(id, teacher, 'permanent');
    assert.equal(permanent.ok, true);
    assert.equal(permanent.data.resolutionNote, 'Made permanent');
    assert.equal((await ruleOf(groupId, host))?.expiresAt, null);
    assert.equal((await accessOf(id, teacher)).expiresAt, null);
    assert.deepEqual(published, [groupId, groupId]);

    const unavailable = await requestService.setRequestDuration(id, teacher, 'class');
    assert.deepEqual(unavailable, {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Class duration is not available for this request',
        reason: 'class_duration_unavailable',
      },
    });
  });

  void test('a teacher of another group is refused everywhere', async () => {
    const owner = await createGroup();
    const other = await createGroup();
    const host = randomHost();
    await seedRule(owner.groupId, host);
    const id = await seedRequest(owner.groupId, host);
    const ownId = await seedRequest(other.groupId, randomHost());
    const rules = await rulesOf(owner.groupId);

    const results = [
      await requestService.allowRequest(id, other.teacher, {
        scope: 'host',
        unblock: false,
        duration: 'permanent',
      }),
      await requestService.setRequestDuration(id, other.teacher, '1h'),
      await requestService.revokeRequest(id, other.teacher, 'remove_rules'),
      await requestService.restoreRequest(id, other.teacher, {
        removedRules: [],
        blockedHost: host,
        blockWasDisabled: false,
      }),
      await requestService.clearRequestHistory([ownId, id], other.teacher),
    ];

    for (const result of results) {
      assert.equal(result.ok, false);
      assert.equal(result.error.code, 'FORBIDDEN');
    }
    assert.deepEqual(await rulesOf(owner.groupId), rules);
    assert.equal((await statusOf(id)).status, 'approved');
    assert.equal((await statusOf(ownId)).status, 'approved');
  });

  void test('clearing history keeps pending requests and every rule', async () => {
    const { groupId, teacher } = await createGroup();
    const host = randomHost();
    await seedRule(groupId, host);
    await seedRule(groupId, randomHost(), { type: 'blocked_subdomain' });
    const approved = await seedRequest(groupId, host);
    const rejected = await seedRequest(groupId, randomHost(), 'rejected');
    const pending = await seedRequest(groupId, randomHost(), 'pending');
    const rules = await rulesOf(groupId);

    published.length = 0;
    const cleared = await requestService.clearRequestHistory(
      [approved, rejected, pending, 'req_unknown'],
      teacher
    );

    assert.deepEqual(cleared, { ok: true, data: { deleted: 2 } });
    const left = await db.select().from(requests).where(eq(requests.groupId, groupId));
    assert.deepEqual(
      left.map((request) => request.id),
      [pending]
    );
    assert.deepEqual(await rulesOf(groupId), rules);
    assert.deepEqual(published, []);
  });

  void test('the router exposes the five procedures to a teacher', async () => {
    const { groupId, teacher } = await createGroup();
    const host = randomHost();
    const id = await seedRequest(groupId, host, 'rejected');
    await db
      .insert(users)
      .values({
        id: teacher.sub,
        email: teacher.email,
        name: teacher.name,
        passwordHash: 'placeholder',
        isActive: true,
        emailVerified: true,
      })
      .onConflictDoNothing();
    const headers = {
      Authorization: `Bearer ${generateAccessToken(
        {
          id: teacher.sub,
          email: teacher.email,
          name: teacher.name,
          passwordHash: 'placeholder',
          googleId: undefined,
          isActive: true,
          emailVerified: true,
          createdAt: new Date().toISOString(),
          updatedAt: new Date().toISOString(),
        },
        [{ role: 'teacher', groupIds: [groupId] }]
      )}`,
    };

    const call = async (procedure: string, input: unknown): Promise<unknown> => {
      const response = await trpcMutate(procedure, input, headers);
      const body = await parseTRPC(response);
      assert.equal(response.status, 200, `${procedure}: ${body.error ?? ''}`);
      return body.data;
    };

    await call('requests.allow', { id });
    await call('requests.setDuration', { id, duration: '1h' });
    const { undo } = (await call('requests.revoke', { id, mode: 'remove_rules' })) as {
      undo: unknown;
    };
    assert.deepEqual(await call('requests.restore', { id, undo }), { restored: true });
    assert.deepEqual(await call('requests.clearHistory', { ids: [id] }), { deleted: 1 });

    const missing = await trpcMutate(
      'requests.revoke',
      { id: 'req_unknown', mode: 'remove_rules' },
      headers
    );
    assert.equal(missing.status, 404);
  });
});
