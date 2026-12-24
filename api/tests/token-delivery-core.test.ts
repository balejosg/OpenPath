import { after, before, beforeEach, describe, mock, test } from 'node:test';
import assert from 'node:assert';

import { CANONICAL_GROUP_IDS, createFixtureClassroom, ensureWhitelistGroup } from './fixtures.js';
import { db } from '../src/db/index.js';
import { getRows } from '../src/lib/utils.js';
import * as classroomStorage from '../src/lib/classroom-storage.js';
import * as groupsStorage from '../src/lib/groups-storage.js';
import { config, setConfigForTests } from '../src/config.js';
import { logger } from '../src/lib/logger.js';
import { createMachineRequestToken } from '../src/lib/machine-request-token.js';
import { hashMachineToken } from '../src/lib/machine-download-token.js';
import { buildWhitelistEtag } from '../src/lib/server-assets.js';
import {
  createBlockedSubdomainRule,
  extractMachineToken,
  startTokenDeliveryHarness,
  type TokenDeliveryHarness,
} from './token-delivery-harness.js';
import { sql } from 'drizzle-orm';

let harness: TokenDeliveryHarness;

void describe('Token delivery core flows', { timeout: 30000 }, async () => {
  before(async () => {
    harness = await startTokenDeliveryHarness();
  });

  after(async () => {
    await harness.close();
  });

  await describe('POST /api/setup/validate-token', async () => {
    await test('should validate correct registration token', async () => {
      const response = await fetch(`${harness.apiUrl}/api/setup/validate-token`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ token: harness.registrationToken }),
      });

      assert.strictEqual(response.status, 200);
      const data = (await response.json()) as { valid: boolean };
      assert.strictEqual(data.valid, true);
    });

    await test('should reject invalid registration token', async () => {
      const response = await fetch(`${harness.apiUrl}/api/setup/validate-token`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ token: 'invalid-token' }),
      });

      assert.strictEqual(response.status, 200);
      const data = (await response.json()) as { valid: boolean };
      assert.strictEqual(data.valid, false);
    });

    await test('should return false for missing token', async () => {
      const response = await fetch(`${harness.apiUrl}/api/setup/validate-token`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({}),
      });

      assert.strictEqual(response.status, 200);
      const data = (await response.json()) as { valid: boolean };
      assert.strictEqual(data.valid, false);
    });
  });

  await describe('POST /api/machines/register', async () => {
    beforeEach(async () => {
      await db.execute(sql.raw('DELETE FROM machines'));
    });

    await test('should register machine and return tokenized URL', async () => {
      await createFixtureClassroom({
        name: 'TestClassroom',
        groupId: CANONICAL_GROUP_IDS.testGroup,
      });

      const response = await fetch(`${harness.apiUrl}/api/machines/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${harness.registrationToken}`,
        },
        body: JSON.stringify({
          hostname: 'test-pc-001',
          classroomName: 'TestClassroom',
          version: '1.0.0',
        }),
      });

      assert.strictEqual(response.status, 200);
      const data = (await response.json()) as { success: boolean; whitelistUrl: string };
      assert.strictEqual(data.success, true);
      assert.ok(data.whitelistUrl.includes('/w/'));
      assert.ok(data.whitelistUrl.includes('/whitelist.txt'));
    });

    await test('should reject without authorization header', async () => {
      const response = await fetch(`${harness.apiUrl}/api/machines/register`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          hostname: 'test-pc-001',
          classroomName: 'TestClassroom',
        }),
      });

      assert.strictEqual(response.status, 401);
    });

    await test('should reject invalid registration token', async () => {
      const response = await fetch(`${harness.apiUrl}/api/machines/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: 'Bearer invalid-token',
        },
        body: JSON.stringify({
          hostname: 'test-pc-001',
          classroomName: 'TestClassroom',
        }),
      });

      assert.strictEqual(response.status, 403);
    });

    await test('should reject missing hostname', async () => {
      const response = await fetch(`${harness.apiUrl}/api/machines/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${harness.registrationToken}`,
        },
        body: JSON.stringify({
          classroomName: 'TestClassroom',
        }),
      });

      assert.strictEqual(response.status, 400);
    });

    await test('should reject non-existent classroom', async () => {
      const response = await fetch(`${harness.apiUrl}/api/machines/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${harness.registrationToken}`,
        },
        body: JSON.stringify({
          hostname: 'test-pc-001',
          classroomName: 'NonExistentClassroom',
        }),
      });

      assert.strictEqual(response.status, 404);
    });
  });

  await describe('machine token rotation over HTTP', async () => {
    let machineHostname = '';
    let machineToken = '';

    before(async () => {
      await createFixtureClassroom({ name: 'RotateTestClassroom', groupId: 'rotate-group' });

      const response = await fetch(`${harness.apiUrl}/api/machines/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${harness.registrationToken}`,
        },
        body: JSON.stringify({
          hostname: 'rotate-test-pc',
          classroomName: 'RotateTestClassroom',
        }),
      });

      assert.strictEqual(response.status, 200);
      const data = (await response.json()) as {
        machineHostname?: string;
        reportedHostname?: string;
        whitelistUrl?: string;
      };
      assert.ok(data.machineHostname);
      assert.strictEqual(data.reportedHostname, 'rotate-test-pc');
      assert.ok(data.whitelistUrl);
      machineHostname = data.machineHostname;
      machineToken = extractMachineToken(data.whitelistUrl);
    });

    await test('is gone and leaves the machine token unchanged', async () => {
      const before = await classroomStorage.getMachineByHostname(machineHostname);
      assert.ok(before?.downloadTokenHash);

      for (const authorization of [`Bearer ${machineToken}`, 'Bearer wrong-secret', undefined]) {
        const response = await fetch(
          `${harness.apiUrl}/api/machines/${machineHostname}/rotate-download-token`,
          {
            method: 'POST',
            headers: {
              'Content-Type': 'application/json',
              ...(authorization ? { Authorization: authorization } : {}),
            },
          }
        );

        assert.strictEqual(response.status, 404);
        assert.ok(!(await response.text()).includes('/w/'));
      }

      const after = await classroomStorage.getMachineByHostname(machineHostname);
      assert.strictEqual(after?.downloadTokenHash, before.downloadTokenHash);
      assert.strictEqual(after.downloadTokenHash, hashMachineToken(machineToken));
    });
  });

  await describe('GET /w/:machineToken/whitelist.txt', async () => {
    let machineToken = '';
    let whitelistClassroomId = '';

    before(async () => {
      whitelistClassroomId = await createFixtureClassroom({
        name: 'WhitelistETagClassroom',
        groupId: 'etag-group',
      });

      const registerResponse = await fetch(`${harness.apiUrl}/api/machines/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${harness.registrationToken}`,
        },
        body: JSON.stringify({
          hostname: 'etag-test-pc-001',
          classroomName: 'WhitelistETagClassroom',
          version: '1.0.0',
        }),
      });
      assert.strictEqual(registerResponse.status, 200);
      const registerData = (await registerResponse.json()) as { whitelistUrl: string };
      machineToken = extractMachineToken(registerData.whitelistUrl);
    });

    await test('should return ETag and support 304 for valid token', async () => {
      const response = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
      assert.strictEqual(response.status, 200);

      const etag = response.headers.get('etag');
      assert.ok(etag);

      const notModified = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`, {
        headers: { 'If-None-Match': etag },
      });
      assert.strictEqual(notModified.status, 304);
      assert.strictEqual(await notModified.text(), '');
    });

    await test('should reflect blocked subdomain rule changes immediately for machine-token downloads', async () => {
      const initial = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
      assert.strictEqual(initial.status, 200);
      const initialEtag = initial.headers.get('etag');
      assert.ok(initialEtag);
      assert.ok(!(await initial.text()).includes('## BLOCKED-SUBDOMAINS'));

      await createBlockedSubdomainRule({
        apiUrl: harness.apiUrl,
        accessToken: await harness.loginAdmin(),
        groupId: 'etag-group',
        value: 'cdn.token-delivery.example.com',
        comment: 'Token delivery blocked-subdomain regression',
      });

      const updated = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`, {
        headers: { 'If-None-Match': initialEtag },
      });
      assert.strictEqual(updated.status, 200);

      const updatedEtag = updated.headers.get('etag');
      assert.ok(updatedEtag);
      assert.notStrictEqual(updatedEtag, initialEtag);

      const updatedBody = await updated.text();
      assert.ok(updatedBody.includes('## BLOCKED-SUBDOMAINS'));
      assert.ok(updatedBody.includes('cdn.token-delivery.example.com'));
    });

    await test('should not return 304 when direct rule writes change whitelist content without touching the group', async () => {
      const initial = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
      assert.strictEqual(initial.status, 200);
      const initialEtag = initial.headers.get('etag');
      assert.ok(initialEtag);
      const ruleId = `etag-direct-rule-${Date.now().toString()}`;
      const ruleValue = `${ruleId}.example.com`;

      await db.execute(
        sql.raw(`
          INSERT INTO whitelist_rules (id, group_id, type, value)
          VALUES ('${ruleId}', 'etag-group', 'whitelist', '${ruleValue}')
          ON CONFLICT (group_id, type, value) DO NOTHING
        `)
      );

      const updated = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`, {
        headers: { 'If-None-Match': initialEtag },
      });
      assert.strictEqual(updated.status, 200);
      assert.notStrictEqual(updated.headers.get('etag'), initialEtag);

      const updatedBody = await updated.text();
      assert.ok(updatedBody.includes(ruleValue));
    });

    await test('should show a direct rule delete without touching the group on the next request', async () => {
      const suffix = Date.now().toString();
      const ruleId = `etag-delete-${suffix}`;
      const ruleValue = `delete-${suffix}.example.com`;

      await db.execute(
        sql`INSERT INTO whitelist_rules (id, group_id, type, value)
            VALUES (${ruleId}, 'etag-group', 'whitelist', ${ruleValue})`
      );

      const initial = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
      assert.strictEqual(initial.status, 200);
      const initialEtag = initial.headers.get('etag');
      assert.ok(initialEtag);
      assert.ok((await initial.text()).includes(ruleValue));

      await db.execute(sql`DELETE FROM whitelist_rules WHERE id = ${ruleId}`);

      const updated = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`, {
        headers: { 'If-None-Match': initialEtag },
      });
      assert.strictEqual(updated.status, 200);
      assert.notStrictEqual(updated.headers.get('etag'), initialEtag);
      assert.ok(!(await updated.text()).includes(ruleValue));
    });

    await test('should show a direct rule disable without touching the group on the next request', async () => {
      const suffix = Date.now().toString();
      const ruleId = `etag-disable-${suffix}`;
      const ruleValue = `disable-${suffix}.example.com`;

      await db.execute(
        sql`INSERT INTO whitelist_rules (id, group_id, type, value)
            VALUES (${ruleId}, 'etag-group', 'whitelist', ${ruleValue})`
      );

      const initial = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
      assert.strictEqual(initial.status, 200);
      const initialEtag = initial.headers.get('etag');
      assert.ok(initialEtag);
      assert.ok((await initial.text()).includes(ruleValue));

      await db.execute(sql`UPDATE whitelist_rules SET enabled = 0 WHERE id = ${ruleId}`);

      const updated = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`, {
        headers: { 'If-None-Match': initialEtag },
      });
      assert.strictEqual(updated.status, 200);
      assert.notStrictEqual(updated.headers.get('etag'), initialEtag);
      assert.ok(!(await updated.text()).includes(ruleValue));

      await db.execute(sql`DELETE FROM whitelist_rules WHERE id = ${ruleId}`);
    });

    await test('should serve #DESACTIVADO while the group is disabled and restore the list after re-enabling', async () => {
      const enabledResponse = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
      assert.strictEqual(enabledResponse.status, 200);
      const enabledEtag = enabledResponse.headers.get('etag');
      const enabledBody = await enabledResponse.text();
      assert.ok(enabledEtag);
      assert.ok(!enabledBody.includes('#DESACTIVADO'));

      let disabledEtag: string | undefined;
      try {
        await db.execute(sql`UPDATE whitelist_groups SET enabled = 0 WHERE id = 'etag-group'`);

        const disabledResponse = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`, {
          headers: { 'If-None-Match': enabledEtag },
        });
        assert.strictEqual(disabledResponse.status, 200);
        disabledEtag = disabledResponse.headers.get('etag') ?? undefined;
        assert.ok(disabledEtag);
        assert.notStrictEqual(disabledEtag, enabledEtag);
        assert.strictEqual(await disabledResponse.text(), '#DESACTIVADO\n');
      } finally {
        await db.execute(sql`UPDATE whitelist_groups SET enabled = 1 WHERE id = 'etag-group'`);
      }

      assert.ok(disabledEtag);
      const restoredResponse = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`, {
        headers: { 'If-None-Match': disabledEtag },
      });
      assert.strictEqual(restoredResponse.status, 200);
      assert.strictEqual(restoredResponse.headers.get('etag'), enabledEtag);
      assert.strictEqual(await restoredResponse.text(), enabledBody);
    });

    await test('should serve the other group when the classroom active group switches', async () => {
      const secondGroupId = 'etag-group-2';
      const secondRuleValue = `second-group-${Date.now().toString()}.example.com`;
      await ensureWhitelistGroup(secondGroupId);
      await db.execute(
        sql`INSERT INTO whitelist_rules (id, group_id, type, value)
            VALUES ('etag-group-2-rule', ${secondGroupId}, 'whitelist', ${secondRuleValue})`
      );

      const firstBody = await (
        await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`)
      ).text();
      assert.ok(!firstBody.includes(secondRuleValue));

      try {
        await classroomStorage.setActiveGroup(whitelistClassroomId, secondGroupId);
        const secondBody = await (
          await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`)
        ).text();
        assert.ok(secondBody.includes(secondRuleValue));
        assert.ok(!secondBody.includes('## BLOCKED-SUBDOMAINS'));

        await classroomStorage.setActiveGroup(whitelistClassroomId, 'etag-group');
        const restoredBody = await (
          await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`)
        ).text();
        assert.strictEqual(restoredBody, firstBody);

        await classroomStorage.setActiveGroup(whitelistClassroomId, secondGroupId);
        const switchedAgain = await (
          await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`)
        ).text();
        assert.strictEqual(switchedAgain, secondBody);
      } finally {
        await classroomStorage.setActiveGroup(whitelistClassroomId, 'etag-group');
      }
    });

    await test('should ignore an expired group exemption and fall back to the classroom group', async () => {
      const exemptionGroupId = 'etag-expired-exemption-group';
      const exemptionRuleValue = `expired-exemption-${Date.now().toString()}.example.com`;
      await ensureWhitelistGroup(exemptionGroupId);
      await db.execute(
        sql`INSERT INTO whitelist_rules (id, group_id, type, value)
            VALUES ('etag-expired-exemption-rule', ${exemptionGroupId}, 'whitelist', ${exemptionRuleValue})`
      );

      const tokenHash = hashMachineToken(machineToken);
      const machineRows = getRows<{ id: string; classroom_id: string }>(
        await db.execute(
          sql`SELECT id, classroom_id FROM machines WHERE download_token_hash = ${tokenHash}`
        )
      );
      const machine = machineRows[0];
      assert.ok(machine);

      await db.execute(
        sql`INSERT INTO machine_exemptions (id, machine_id, classroom_id, group_id, source, expires_at)
            VALUES ('etag-expired-exemption', ${machine.id}, ${machine.classroom_id}, ${exemptionGroupId}, 'operational', now() - interval '1 minute')`
      );

      try {
        const response = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
        assert.strictEqual(response.status, 200);
        const body = await response.text();
        assert.ok(!body.includes(exemptionRuleValue));
        assert.ok(body.includes('## BLOCKED-SUBDOMAINS'));
      } finally {
        await db.execute(sql`DELETE FROM machine_exemptions WHERE id = 'etag-expired-exemption'`);
        await db.execute(sql`DELETE FROM whitelist_groups WHERE id = ${exemptionGroupId}`);
      }
    });

    await test('should keep the ETag formula unchanged', async () => {
      const response = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
      assert.strictEqual(response.status, 200);
      const etag = response.headers.get('etag');
      assert.ok(etag);

      const group = await groupsStorage.getGroupMetaById('etag-group');
      const content = await groupsStorage.exportGroup('etag-group');
      assert.ok(group);
      assert.ok(content);
      assert.strictEqual(
        etag,
        buildWhitelistEtag({
          groupId: group.id,
          updatedAt: group.updatedAt,
          enabled: group.enabled,
          content,
        })
      );
    });

    await test('should answer 503 without fail-open content when the lookup fails', async () => {
      const select = mock.method(db, 'select', () => {
        throw new Error('database unavailable');
      });

      try {
        const response = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
        assert.strictEqual(response.status, 503);
        assert.strictEqual(response.headers.get('cache-control'), 'no-store');
        assert.ok(!(await response.text()).includes('#DESACTIVADO'));
      } finally {
        select.mock.restore();
      }
    });

    await test('should log an unknown token once, by hash only', async () => {
      const unknownToken = `unknown-${Date.now().toString()}`;
      const warn = mock.method(logger, 'warn');

      try {
        await fetch(`${harness.apiUrl}/w/${unknownToken}/whitelist.txt`);
        await fetch(`${harness.apiUrl}/w/${unknownToken}/whitelist.txt`);

        const logged = warn.mock.calls.map((call) => JSON.stringify(call.arguments));
        assert.strictEqual(
          logged.filter((line) => line.includes(hashMachineToken(unknownToken))).length,
          1
        );
        assert.ok(logged.every((line) => !line.includes(unknownToken)));
      } finally {
        warn.mock.restore();
      }
    });

    await test('should return fail-open for invalid token', async () => {
      const response = await fetch(`${harness.apiUrl}/w/invalid-token-here/whitelist.txt`);
      assert.strictEqual(response.status, 200);
      assert.ok((await response.text()).includes('#DESACTIVADO'));
    });

    await test('should return fail-open for missing token', async () => {
      const response = await fetch(`${harness.apiUrl}/w/whitelist.txt`);
      const text = await response.text();
      assert.ok(text.includes('#DESACTIVADO') || response.status !== 200);
    });

    await test('should serve the unrestricted static etag for manual free browsing', async () => {
      const grouped = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
      const groupedEtag = grouped.headers.get('etag');
      assert.ok(groupedEtag);

      try {
        await classroomStorage.setActiveGroup(whitelistClassroomId, null, {
          unrestricted: true,
        });

        const unrestricted = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`);
        assert.strictEqual(unrestricted.status, 200);
        const unrestrictedEtag = unrestricted.headers.get('etag');
        assert.ok(unrestrictedEtag);
        assert.notStrictEqual(unrestrictedEtag, groupedEtag);
        assert.ok((await unrestricted.text()).includes('#DESACTIVADO'));

        const notModified = await fetch(`${harness.apiUrl}/w/${machineToken}/whitelist.txt`, {
          headers: { 'If-None-Match': unrestrictedEtag },
        });
        assert.strictEqual(notModified.status, 304);
      } finally {
        await classroomStorage.setActiveGroup(whitelistClassroomId, 'etag-group');
      }
    });
  });

  await describe('unknown machine tokens', async () => {
    let enrolledToken = '';
    let removedToken = '';
    let requestToken = '';

    const fetchWhitelist = (token?: string): Promise<Response> =>
      fetch(`${harness.apiUrl}/w/${token === undefined ? '' : `${token}/`}whitelist.txt`);

    async function assertFailOpen(response: Response): Promise<void> {
      assert.strictEqual(response.status, 200);
      assert.strictEqual(response.headers.get('cache-control'), 'no-store, max-age=0');
      assert.strictEqual(response.headers.get('pragma'), 'no-cache');
      assert.strictEqual(response.headers.get('content-type'), 'text/plain; charset=utf-8');
      assert.strictEqual(response.headers.get('x-openpath-token-status'), null);
      assert.strictEqual(await response.text(), '#DESACTIVADO\n');
    }

    async function assertRejected(response: Response): Promise<void> {
      assert.strictEqual(response.status, 403);
      assert.strictEqual(response.headers.get('cache-control'), 'no-store');
      assert.strictEqual(response.headers.get('x-openpath-token-status'), 'rejected');
      assert.deepStrictEqual(await response.json(), {
        success: false,
        code: 'MACHINE_TOKEN_REJECTED',
        error: 'Invalid machine token',
      });
    }

    async function withRejectMode(run: () => Promise<void>): Promise<void> {
      const original = config;
      setConfigForTests({ ...original, machineUnknownTokenMode: 'reject' });
      try {
        await run();
      } finally {
        setConfigForTests(original);
      }
    }

    before(async () => {
      const classroomId = await createFixtureClassroom({
        name: 'UnknownTokenClassroom',
        groupId: CANONICAL_GROUP_IDS.testGroup,
      });
      const enrol = async (hostname: string, token: string): Promise<string> => {
        const machine = await classroomStorage.registerMachine({ hostname, classroomId });
        const tokenHash = hashMachineToken(token);
        await classroomStorage.setMachineDownloadTokenHash(machine.id, tokenHash);
        const issued = createMachineRequestToken({ id: machine.id, downloadTokenHash: tokenHash });
        assert.ok(issued);
        return issued;
      };

      enrolledToken = 'enrolled-machine-token';
      removedToken = 'removed-machine-token';
      requestToken = await enrol('unknown-token-kept', enrolledToken);
      await enrol('unknown-token-removed', removedToken);
      assert.strictEqual(await classroomStorage.deleteMachine('unknown-token-removed'), true);
    });

    await test('observe mode keeps failing open, byte for byte', async () => {
      for (const token of [undefined, 'never-issued', removedToken, requestToken]) {
        await assertFailOpen(await fetchWhitelist(token));
      }
    });

    await test('reject mode refuses tokens the server never removed', async () => {
      await withRejectMode(async () => {
        for (const token of [undefined, 'never-issued', requestToken]) {
          await assertRejected(await fetchWhitelist(token));
        }
      });
    });

    await test('reject mode still fails open for a removed machine', async () => {
      await withRejectMode(async () => {
        await assertFailOpen(await fetchWhitelist(removedToken));
      });
    });

    await test('reject mode keeps serving an enrolled machine', async () => {
      await withRejectMode(async () => {
        const response = await fetchWhitelist(enrolledToken);
        assert.strictEqual(response.status, 200);
        assert.strictEqual(response.headers.get('x-openpath-token-status'), null);
        assert.ok(!(await response.text()).includes('#DESACTIVADO'));
      });
    });

    await test('reject mode neither opens nor rejects when removals cannot be read', async () => {
      await db.execute(sql`ALTER TABLE removed_machine_tokens RENAME TO removed_tokens_off`);
      try {
        await withRejectMode(async () => {
          const response = await fetchWhitelist('never-issued');
          assert.strictEqual(response.status, 503);
          assert.strictEqual(response.headers.get('cache-control'), 'no-store');
          assert.strictEqual(response.headers.get('x-openpath-token-status'), null);
          assert.ok(!(await response.text()).includes('#DESACTIVADO'));
        });
        await assertFailOpen(await fetchWhitelist('never-issued'));
      } finally {
        await db.execute(sql`ALTER TABLE removed_tokens_off RENAME TO removed_machine_tokens`);
      }
    });
  });

  await describe('GET /api/machines/client-config', async () => {
    let machineToken = '';
    let registeredRequestToken = '';

    before(async () => {
      await createFixtureClassroom({
        name: 'ClientConfigClassroom',
        groupId: 'client-config-group',
        captivePortalDomains: ['nce.wedu.comunidad.madrid'],
      });

      const registerResponse = await fetch(`${harness.apiUrl}/api/machines/register`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${harness.registrationToken}`,
        },
        body: JSON.stringify({
          hostname: 'client-config-pc-001',
          classroomName: 'ClientConfigClassroom',
          version: '1.0.0',
        }),
      });
      assert.strictEqual(registerResponse.status, 200);
      const registerData = (await registerResponse.json()) as {
        whitelistUrl: string;
        requestToken: string;
      };
      machineToken = extractMachineToken(registerData.whitelistUrl);
      registeredRequestToken = registerData.requestToken;
    });

    await test('returns the request token without writing any token to the logs', async () => {
      // The logger writes to stdout; keep what it writes while still passing it on.
      const lines: string[] = [];
      const write = process.stdout.write.bind(process.stdout);
      const stdout = mock.method(process.stdout, 'write', (chunk: string | Uint8Array) => {
        lines.push(String(chunk));
        return write(chunk);
      });
      try {
        const response = await fetch(`${harness.apiUrl}/api/machines/client-config`, {
          headers: { Authorization: `Bearer ${machineToken}` },
        });
        assert.strictEqual(response.status, 200);
        const data = (await response.json()) as { requestToken?: string };
        assert.ok(registeredRequestToken);
        assert.strictEqual(data.requestToken, registeredRequestToken);
        await new Promise((resolve) => setTimeout(resolve, 50));
      } finally {
        stdout.mock.restore();
      }

      const written = lines.join('');
      assert.ok(written.includes('/api/machines/client-config'), 'the request was logged');
      assert.ok(!written.includes(registeredRequestToken));
      assert.ok(!written.includes(machineToken));
    });

    await test('returns classroom captive portal domains for the machine token', async () => {
      const response = await fetch(`${harness.apiUrl}/api/machines/client-config`, {
        headers: { Authorization: `Bearer ${machineToken}` },
      });

      assert.strictEqual(response.status, 200);
      const data = (await response.json()) as {
        success?: boolean;
        captivePortalDomains?: string[];
      };
      assert.strictEqual(data.success, true);
      assert.deepStrictEqual(data.captivePortalDomains, ['nce.wedu.comunidad.madrid']);
    });
  });

  await describe('GET /export/:name.txt', async () => {
    before(async () => {
      await createFixtureClassroom({ name: 'ExportETagClassroom', groupId: 'etag-export-group' });

      await db.execute(
        sql.raw(`
        UPDATE whitelist_groups
        SET visibility = 'instance_public'
        WHERE name = 'etag-export-group'
      `)
      );
    });

    await test('should return ETag and support 304', async () => {
      const response = await fetch(`${harness.apiUrl}/export/etag-export-group.txt`);
      assert.strictEqual(response.status, 200);

      const etag = response.headers.get('etag');
      assert.ok(etag);

      const notModified = await fetch(`${harness.apiUrl}/export/etag-export-group.txt`, {
        headers: { 'If-None-Match': etag },
      });
      assert.strictEqual(notModified.status, 304);
      assert.strictEqual(await notModified.text(), '');
    });
  });
});
