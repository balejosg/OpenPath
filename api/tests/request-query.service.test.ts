import assert from 'node:assert/strict';
import { after, before, describe, test } from 'node:test';
import { eq, inArray } from 'drizzle-orm';

import { db, requests, users, whitelistGroups, whitelistRules } from '../src/db/index.js';
import * as groupsStorage from '../src/lib/groups-storage.js';
import * as requestQueryService from '../src/services/request-query.service.js';
import type { JWTPayload } from '../src/lib/auth.js';
import { insertWhitelistGroup, registerRequestApiLifecycle } from './request-api-test-harness.js';

const RUN_ID = Math.random().toString(36).slice(2, 8);
const GROUP_ID = `rqbc-${RUN_ID}`;
const OWNED_GROUP_ID = `rqown-${RUN_ID}`;
const OWNER_USER_ID = `rqowner-${RUN_ID}`;
const REQUEST_IDS = [`rqp-${RUN_ID}`, `rqa-${RUN_ID}`, `rqo-${RUN_ID}`];

const adminUser: JWTPayload = {
  sub: 'request-query-admin',
  email: 'request-query-admin@example.test',
  name: 'Request Query Admin',
  roles: [{ role: 'admin', groupIds: [] }],
  type: 'access',
};

registerRequestApiLifecycle();

void describe('request-query block cause', () => {
  before(async () => {
    await insertWhitelistGroup(GROUP_ID);
    await db.insert(users).values({
      id: OWNER_USER_ID,
      email: `${OWNER_USER_ID}@example.test`,
      name: 'Request Query Owner',
    });
    await db.insert(whitelistGroups).values({
      id: OWNED_GROUP_ID,
      name: OWNED_GROUP_ID,
      displayName: 'Owned Query Group',
      ownerUserId: OWNER_USER_ID,
    });
    const blockedRule = await groupsStorage.createRule(
      GROUP_ID,
      'blocked_subdomain',
      'gemini.google.com',
      null
    );
    assert.equal(blockedRule.success, true);

    await db.insert(requests).values([
      {
        id: REQUEST_IDS[0] ?? '',
        domain: 'gemini.google.com',
        requesterEmail: 'student@example.test',
        groupId: GROUP_ID,
        status: 'pending',
      },
      {
        id: REQUEST_IDS[1] ?? '',
        domain: 'gemini.google.com',
        requesterEmail: 'student@example.test',
        groupId: GROUP_ID,
        status: 'approved',
      },
      {
        id: REQUEST_IDS[2] ?? '',
        domain: 'owned.example.test',
        requesterEmail: 'student@example.test',
        groupId: OWNED_GROUP_ID,
        status: 'pending',
      },
    ]);
  });

  after(async () => {
    await db.delete(requests).where(inArray(requests.id, REQUEST_IDS));
    await db.delete(whitelistRules).where(eq(whitelistRules.groupId, GROUP_ID));
    await db.delete(whitelistGroups).where(inArray(whitelistGroups.id, [GROUP_ID, OWNED_GROUP_ID]));
    await db.delete(users).where(eq(users.id, OWNER_USER_ID));
  });

  void test('listRequests attaches blockCause to pending only', async () => {
    const listed = await requestQueryService.listRequests(null, adminUser);
    const own = listed.filter((request) => request.groupId === GROUP_ID);
    const pending = own.find((request) => request.id === REQUEST_IDS[0]);
    const approved = own.find((request) => request.id === REQUEST_IDS[1]);

    assert.ok(pending);
    assert.deepEqual(pending.blockCause, {
      kind: 'blocked_by_rule',
      matchedRule: 'gemini.google.com',
    });

    assert.ok(approved);
    assert.equal(approved.blockCause, undefined);
  });

  void test('listRequests own scope only returns requests from groups owned by the admin', async () => {
    const ownerAdmin: JWTPayload = { ...adminUser, sub: OWNER_USER_ID };
    const listed = await requestQueryService.listRequests('pending', ownerAdmin, 'own');

    assert.deepEqual(
      listed.map((request) => request.id),
      [REQUEST_IDS[2]]
    );
  });

  void test('getRequest attaches blockCause to a pending request', async () => {
    const result = await requestQueryService.getRequest(REQUEST_IDS[0] ?? '', adminUser);

    assert.equal(result.ok, true);
    assert.deepEqual(result.data.blockCause, {
      kind: 'blocked_by_rule',
      matchedRule: 'gemini.google.com',
    });
  });

  void test('exposes status, stats, groups, blocked domains and approval scope helpers', async () => {
    const status = await requestQueryService.getRequestStatus(REQUEST_IDS[0] ?? '');
    assert.equal(status.ok, true);
    assert.equal(status.data.domain, 'gemini.google.com');
    assert.equal(status.data.status, 'pending');

    const missingStatus = await requestQueryService.getRequestStatus('missing-request');
    assert.deepEqual(missingStatus, {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
    });

    const stats = await requestQueryService.getStats();
    assert.equal(typeof stats.total, 'number');
    assert.equal(typeof stats.pending, 'number');

    const groups = await requestQueryService.listGroupsForUser(adminUser);
    const anonymousGroup = groups.find((group) => group.id === GROUP_ID);
    assert.ok(anonymousGroup);
    assert.equal(anonymousGroup.ownerUserId, null);
    assert.equal(anonymousGroup.ownerName, null);
    const ownedGroup = groups.find((group) => group.id === OWNED_GROUP_ID);
    assert.ok(ownedGroup);
    assert.equal(ownedGroup.ownerUserId, OWNER_USER_ID);
    assert.equal(ownedGroup.ownerName, 'Request Query Owner');

    const blockedDomains = await requestQueryService.listBlockedDomains(GROUP_ID);
    assert.deepEqual(blockedDomains, ['gemini.google.com']);

    const blockedCheck = await requestQueryService.checkDomainBlocked(
      GROUP_ID,
      'gemini.google.com'
    );
    assert.deepEqual(blockedCheck, { blocked: true, matchedRule: 'gemini.google.com' });

    assert.equal(requestQueryService.getApprovalGroupsForUser(adminUser), 'all');

    const missing = await requestQueryService.getRequest('missing-request', adminUser);
    assert.deepEqual(missing, {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'Request not found', reason: 'request_not_found' },
    });
  });
});
