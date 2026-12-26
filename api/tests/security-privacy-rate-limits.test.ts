import { before, describe, test } from 'node:test';
import assert from 'node:assert';

import { registerSecurityLifecycle, request } from './security-test-harness.js';
import { getHostReports } from '../src/lib/health-reports.js';
import { db } from '../src/db/index.js';
import { machines } from '../src/db/schema.js';
import { generateMachineToken, hashMachineToken } from '../src/lib/machine-download-token.js';

registerSecurityLifecycle();

void describe('Security tests - privacy boundaries and public rate limits', () => {
  let machineToken = '';
  let machineHostname = '';

  before(async () => {
    // Provision a machine row directly so we can submit health reports with a
    // valid machine token. The security harness resets the DB before each run,
    // so we insert the row after the harness is up (inside the describe-scoped
    // before hook, which runs after the outer module-level before).
    const cleartext = generateMachineToken();
    const tokenHash = hashMachineToken(cleartext);
    const hostname = `sec-privacy-host-${Date.now().toString()}`;

    await db.insert(machines).values({
      id: `sec-priv-machine-${Date.now().toString()}`,
      hostname,
      downloadTokenHash: tokenHash,
    });

    machineToken = cleartext;
    machineHostname = hostname;
  });

  void test('accepts health reports with unrecognized fields but does not persist them (loose schema, allowlisted storage)', async () => {
    const { status, body } = await request('/trpc/healthReports.submit', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${machineToken}`,
      },
      body: JSON.stringify({
        hostname: machineHostname,
        status: 'OK',
        // Known valid fields
        dnsmasqRunning: true,
        dnsResolving: true,
        failCount: 0,
        actions: '',
        version: '9.9.9',
        // Unknown telemetry fields that must NOT be persisted (privacy boundary)
        browsingHistory: ['forbidden-site.com'],
        unknownTelemetryField: `leak-test-${Date.now().toString()}`,
      }),
    });

    // 1. Submission must succeed — the loose schema accepts unknown fields.
    assert.strictEqual(
      status,
      200,
      `health report submission should succeed, got ${String(status)}: ${JSON.stringify(body)}`
    );
    const resultData = (body as { result: { data: { success: boolean } } }).result.data;
    assert.strictEqual(resultData.success, true, 'response body should report success');

    // 2. The persisted record must NOT contain unknown fields.
    //    The router's stripUndefined allowlist is the privacy boundary — only
    //    schema-known fields reach storage.
    const hostData = await getHostReports(machineHostname);
    assert.ok(hostData !== null, 'stored host data should exist after submission');

    const latestReport = hostData.reports[0];
    assert.ok(latestReport !== undefined, 'at least one report should be stored');

    const reportKeys = Object.keys(latestReport);

    assert.ok(
      !reportKeys.includes('browsingHistory'),
      'browsingHistory must not be persisted (privacy boundary violated)'
    );
    assert.ok(
      !reportKeys.includes('unknownTelemetryField'),
      'unknownTelemetryField must not be persisted (privacy boundary violated)'
    );

    // Sanity-check: known fields are still present (storage is not empty/broken).
    assert.ok(reportKeys.includes('status'), 'status should be persisted');
    assert.ok(reportKeys.includes('version'), 'version should be persisted');
    assert.strictEqual(latestReport.version, '9.9.9', 'known version field should round-trip');
  });

  void test('rejects domain requests with unrecognized fields', async () => {
    const { body, status } = await request('/trpc/requests.create', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'X-Forwarded-For': '198.51.100.25',
      },
      body: JSON.stringify({
        json: {
          domain: `privacy-test-${Date.now().toString()}.com`,
          reason: 'test',
          requesterEmail: 'user@test.local',
          fullUrl: 'https://example.com/private/path',
        },
      }),
    });

    assert.strictEqual(status, 400);
    const errorMessage = (body as { error: { message: string } }).error.message;
    assert.ok(errorMessage.includes('unrecognized_keys'));
  });

  void test('rate limits failed enrollment PIN exchange attempts per client IP', async () => {
    const statuses: number[] = [];
    for (let index = 0; index < 11; index += 1) {
      const { status } = await request('/api/enroll/pin/exchange', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'X-Forwarded-For': '198.51.100.82',
        },
        body: JSON.stringify({ pin: 'A7K9-3M2P' }),
      });
      statuses.push(status);
    }

    assert.equal(statuses[0], 403);
    assert.ok(statuses.includes(429), `expected rate limit, got ${statuses.join(',')}`);
  });

  void test('limits unblock requests per machine, not per shared classroom IP', async () => {
    const otherToken = generateMachineToken();
    const otherHostname = `sec-other-host-${Date.now().toString()}`;
    await db.insert(machines).values({
      id: `sec-other-machine-${Date.now().toString()}`,
      hostname: otherHostname,
      downloadTokenHash: hashMachineToken(otherToken),
    });

    const submit = (
      token: string,
      hostname: string,
      ip: string
    ): Promise<{ body: unknown; status: number }> =>
      request('/api/requests/submit', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'X-Forwarded-For': ip },
        body: JSON.stringify({ domain: 'shared-ip.example', hostname, token }),
      });

    // Neither machine has a classroom, so every admitted request answers 404.
    const classroomIp = '198.51.100.83';
    for (let index = 0; index < 5; index += 1) {
      const { status } = await submit(machineToken, machineHostname, classroomIp);
      assert.equal(status, 404);
    }

    const sixth = await submit(machineToken, machineHostname, classroomIp);
    assert.equal(sixth.status, 429);
    assert.equal((sixth.body as { code?: string }).code, 'REQUEST_RATE_LIMITED');

    // The API trims the token, so padding it must not open a new quota.
    const paddedToken = await submit(` ${machineToken} `, machineHostname, classroomIp);
    assert.equal(paddedToken.status, 429, 'whitespace around the token must not reset the quota');

    const otherMachine = await submit(otherToken, otherHostname, classroomIp);
    assert.equal(otherMachine.status, 404, 'a classmate behind the same IP keeps its own quota');

    const sameMachineElsewhere = await submit(machineToken, machineHostname, '198.51.100.84');
    assert.equal(sameMachineElsewhere.status, 429, 'changing network must not reset the quota');
  });

  void test('keeps requests without a machine token limited per client IP', async () => {
    const responses = await Promise.all(
      Array.from({ length: 6 }, () =>
        request('/api/requests/submit', {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'X-Forwarded-For': '198.51.100.81',
          },
          body: JSON.stringify({}),
        })
      )
    );

    const blocked = responses.filter((response) => response.status === 429);
    assert.ok(blocked.length > 0);
  });
});
