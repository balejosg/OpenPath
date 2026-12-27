import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { test } from 'node:test';
import { and, eq } from 'drizzle-orm';

import { db, whitelistRules } from '../src/db/index.js';
import * as requestCommandService from '../src/services/request-command.service.js';
import type { JWTPayload } from '../src/lib/auth.js';
import { registerRequestApiLifecycle } from './request-api-test-harness.js';

registerRequestApiLifecycle();

const adminUser: JWTPayload = {
  sub: 'request-command-admin',
  email: 'request-command-admin@example.test',
  name: 'Request Command Admin',
  roles: [{ role: 'admin', groupIds: [] }],
  type: 'access',
};

const userWithoutGroups: JWTPayload = {
  sub: 'request-command-user',
  email: 'request-command-user@example.test',
  name: 'Request Command User',
  roles: [],
  type: 'access',
};

void test('request-command service exports expected mutation entrypoints', () => {
  assert.equal(typeof requestCommandService.createRequest, 'function');
  assert.equal(typeof requestCommandService.approveRequest, 'function');
  assert.equal(typeof requestCommandService.deleteRequest, 'function');
});

void test('request-command service dedupes pending requests per normalized host', async () => {
  const suffix = Date.now().toString();
  const host = `gemini-${suffix}.google.com`;

  const first = await requestCommandService.createRequest({
    domain: `Gemini-${suffix}.Google.com.`,
    reason: 'Exact host request',
    requesterEmail: 'student@example.test',
  });
  assert.equal(first.ok, true);
  assert.equal(first.data.domain, host);

  const duplicate = await requestCommandService.createRequest({
    domain: host,
    reason: 'Duplicate exact host request',
    requesterEmail: 'student@example.test',
  });
  assert.equal(duplicate.ok, false);
  assert.equal(duplicate.error.code, 'CONFLICT');

  const otherHost = await requestCommandService.createRequest({
    domain: `docs-${suffix}.google.com`,
    reason: 'Different subdomain in the same group',
    requesterEmail: 'student@example.test',
  });
  assert.equal(otherHost.ok, true);
});

void test('request-command approveRequest covers permission and validation failures', async () => {
  const suffix = Date.now().toString();
  const created = await requestCommandService.createRequest({
    domain: `approve-errors-${suffix}.example.com`,
    reason: 'Approval error coverage',
    requesterEmail: 'student@example.test',
  });
  assert.equal(created.ok, true);
  const requestId = created.data.id;

  assert.deepEqual(
    await requestCommandService.approveRequest('missing-request', undefined, adminUser, {
      scope: 'host',
      unblock: false,
      duration: 'permanent',
    }),
    {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
    }
  );

  assert.deepEqual(
    await requestCommandService.approveRequest(requestId, undefined, userWithoutGroups, {
      scope: 'host',
      unblock: false,
      duration: 'permanent',
    }),
    {
      ok: false,
      error: {
        code: 'FORBIDDEN',
        message: 'You do not have permission to approve for this group',
        reason: 'group_permission_denied',
      },
    }
  );

  assert.deepEqual(
    await requestCommandService.approveRequest(requestId, `missing-group-${suffix}`, adminUser, {
      scope: 'host',
      unblock: false,
      duration: 'permanent',
    }),
    {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Target group does not exist',
        reason: 'group_not_found',
      },
    }
  );

  const approved = await requestCommandService.approveRequest(requestId, undefined, adminUser, {
    scope: 'host',
    unblock: false,
    duration: 'permanent',
  });
  assert.equal(approved.ok, true);

  assert.deepEqual(
    await requestCommandService.approveRequest(requestId, undefined, adminUser, {
      scope: 'host',
      unblock: false,
      duration: 'permanent',
    }),
    {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Request is already approved',
        reason: 'request_not_pending',
      },
    }
  );
});

for (const rule of ['file://', 'localhost']) {
  void test(`request-command approveRequest turns a ${rule} request into that whitelist rule`, async () => {
    const created = await requestCommandService.createRequest({
      domain: rule,
      reason: 'Local access coverage',
      requesterEmail: 'student@example.test',
    });
    assert.equal(created.ok, true);
    assert.equal(created.data.domain, rule);

    const approved = await requestCommandService.approveRequest(
      created.data.id,
      undefined,
      adminUser,
      { scope: 'family', unblock: false, duration: '1h' }
    );
    assert.equal(approved.ok, true);

    const rows = await db
      .select()
      .from(whitelistRules)
      .where(
        and(eq(whitelistRules.groupId, approved.data.groupId), eq(whitelistRules.value, rule))
      );
    assert.equal(rows.length, 1);
    assert.equal(rows[0]?.type, 'whitelist');
    assert.ok(rows[0].expiresAt);
  });
}

void test('request-command approveRequest creates a temporary 1h rule with a note', async () => {
  const suffix = randomUUID().slice(0, 12);
  const host = `one-hour-${suffix}.example.test`;
  const created = await requestCommandService.createRequest({
    domain: host,
    reason: 'Temporary approval coverage',
    requesterEmail: 'student@example.test',
  });
  assert.equal(created.ok, true);

  const before = Date.now();
  const approved = await requestCommandService.approveRequest(
    created.data.id,
    undefined,
    adminUser,
    { scope: 'host', unblock: false, duration: '1h' }
  );
  assert.equal(approved.ok, true);
  assert.match(approved.data.resolutionNote, /Temporary until \d{2}:\d{2}$/);

  const rows = await db
    .select()
    .from(whitelistRules)
    .where(
      and(
        eq(whitelistRules.groupId, created.data.groupId),
        eq(whitelistRules.type, 'whitelist'),
        eq(whitelistRules.value, host)
      )
    );
  assert.equal(rows.length, 1);
  const [row] = rows;
  assert.ok(row);
  assert.ok(row.expiresAt);
  const delta = row.expiresAt.getTime() - before;
  assert.ok(delta > 3_500_000 && delta < 3_700_000, `unexpected expiry delta ${String(delta)}`);
  assert.equal(row.boundClassroomId, null);
  assert.equal(row.boundGroupSource, null);
  assert.equal(row.restoreDisabled, false);
});

void test('request-command approving permanent over a temporary rule makes it permanent', async () => {
  const suffix = randomUUID().slice(0, 12);
  const host = `make-permanent-${suffix}.example.test`;
  const first = await requestCommandService.createRequest({
    domain: host,
    reason: 'First temporary approval',
    requesterEmail: 'student@example.test',
  });
  assert.equal(first.ok, true);
  const firstApproval = await requestCommandService.approveRequest(
    first.data.id,
    undefined,
    adminUser,
    { scope: 'host', unblock: false, duration: '2h' }
  );
  assert.equal(firstApproval.ok, true);

  const second = await requestCommandService.createRequest({
    domain: host,
    reason: 'Second permanent approval',
    requesterEmail: 'student@example.test',
  });
  assert.equal(second.ok, true);
  const secondApproval = await requestCommandService.approveRequest(
    second.data.id,
    undefined,
    adminUser,
    { scope: 'host', unblock: false, duration: 'permanent' }
  );
  assert.equal(secondApproval.ok, true);
  assert.doesNotMatch(secondApproval.data.resolutionNote, /Temporary until/);

  const rows = await db
    .select()
    .from(whitelistRules)
    .where(
      and(
        eq(whitelistRules.groupId, first.data.groupId),
        eq(whitelistRules.type, 'whitelist'),
        eq(whitelistRules.value, host)
      )
    );
  assert.equal(rows.length, 1);
  const [row] = rows;
  assert.ok(row);
  assert.equal(row.expiresAt, null);
  assert.equal(row.restoreDisabled, false);
});

void test('request-command temporary approval of an already allowed domain adds no temporary note', async () => {
  const suffix = randomUUID().slice(0, 12);
  const host = `already-allowed-${suffix}.example.test`;
  const first = await requestCommandService.createRequest({
    domain: host,
    reason: 'Permanent approval first',
    requesterEmail: 'student@example.test',
  });
  assert.equal(first.ok, true);
  const permanent = await requestCommandService.approveRequest(
    first.data.id,
    undefined,
    adminUser,
    { scope: 'host', unblock: false, duration: 'permanent' }
  );
  assert.equal(permanent.ok, true);

  const second = await requestCommandService.createRequest({
    domain: host,
    reason: 'Temporary approval of an allowed domain',
    requesterEmail: 'student@example.test',
  });
  assert.equal(second.ok, true);
  const temporary = await requestCommandService.approveRequest(
    second.data.id,
    undefined,
    adminUser,
    { scope: 'host', unblock: false, duration: '1h' }
  );
  assert.equal(temporary.ok, true);
  assert.equal(temporary.data.resolutionNote, `Already allowed by ${host}`);

  const rows = await db
    .select()
    .from(whitelistRules)
    .where(
      and(
        eq(whitelistRules.groupId, first.data.groupId),
        eq(whitelistRules.type, 'whitelist'),
        eq(whitelistRules.value, host)
      )
    );
  assert.equal(rows.length, 1);
  assert.equal(rows[0]?.expiresAt, null);
});

void test('request-command rejects temporary unblock approvals and unavailable class duration', async () => {
  const suffix = randomUUID().slice(0, 12);
  const host = `reject-temp-${suffix}.example.test`;
  const created = await requestCommandService.createRequest({
    domain: host,
    reason: 'Temporary rejection coverage',
    requesterEmail: 'student@example.test',
  });
  assert.equal(created.ok, true);

  const unblock = await requestCommandService.approveRequest(
    created.data.id,
    undefined,
    adminUser,
    { scope: 'host', unblock: true, duration: '1h' }
  );
  assert.deepEqual(unblock, {
    ok: false,
    error: {
      code: 'BAD_REQUEST',
      message: 'Temporary approval is not available when unblocking blocked rules',
      reason: 'temporary_with_unblock',
    },
  });

  const classApproval = await requestCommandService.approveRequest(
    created.data.id,
    undefined,
    adminUser,
    { scope: 'host', unblock: false, duration: 'class' }
  );
  assert.deepEqual(classApproval, {
    ok: false,
    error: {
      code: 'BAD_REQUEST',
      message: 'Class duration is not available for this request',
      reason: 'class_duration_unavailable',
    },
  });

  const rows = await db
    .select()
    .from(whitelistRules)
    .where(
      and(
        eq(whitelistRules.groupId, created.data.groupId),
        eq(whitelistRules.type, 'whitelist'),
        eq(whitelistRules.value, host)
      )
    );
  assert.equal(rows.length, 0);
});

void test('request-command service deletes existing requests and reports missing ids', async () => {
  const created = await requestCommandService.createRequest({
    domain: `delete-service-${Date.now().toString()}.example.com`,
    reason: 'Cover request command deletion',
    requesterEmail: 'student@example.test',
  });
  assert.equal(created.ok, true);
  assert.ok(created.data.id);

  const requestId = created.data.id;
  assert.deepEqual(await requestCommandService.deleteRequest(requestId), {
    ok: true,
    data: { success: true },
  });

  assert.deepEqual(await requestCommandService.deleteRequest(requestId), {
    ok: false,
    error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
  });
});
