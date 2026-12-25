import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { after, before, describe, test } from 'node:test';
import { eq } from 'drizzle-orm';

import { db } from '../src/db/index.js';
import { classroomEnrollmentPins } from '../src/db/schema.js';
import { startHttpTestHarness, type HttpTestHarness } from './http-test-harness.js';
import { assertStatus, bearerAuth, parseTRPC, uniqueEmail } from './test-utils.js';

let harness: HttpTestHarness;
let root: string;
let adminToken: string;
let classroomId: string;

before(async () => {
  root = await mkdtemp(path.join(tmpdir(), 'openpath-enrollment-pin-http-'));
  harness = await startHttpTestHarness({
    env: {
      DATA_DIR: path.join(root, 'data'),
      JWT_SECRET: 'enrollment-pin-http-test-secret',
      PUBLIC_URL: 'https://openpath.example.test',
    },
    resetDb: true,
    readyDelayMs: 250,
  });

  adminToken = (await harness.bootstrapAdminSession({ name: 'PIN Admin' })).accessToken;
  const classroomResponse = await harness.trpcMutate(
    'classrooms.create',
    { name: 'pin-classroom', displayName: 'PIN Classroom' },
    bearerAuth(adminToken)
  );
  assertStatus(classroomResponse, 200);
  const classroomPayload = (await parseTRPC(classroomResponse)) as { data?: { id?: string } };
  classroomId = classroomPayload.data?.id ?? '';
  assert.ok(classroomId);
});

after(async () => {
  await harness.close();
  await rm(root, { recursive: true, force: true });
});

void describe('OpenPath enrollment PIN HTTP surface', () => {
  void test('admin generates, reads, exchanges, and revokes a temporary classroom PIN without storing plaintext', async () => {
    const inactive = await harness.trpcQuery(
      'enrollmentPin.getActivePin',
      { classroomId },
      bearerAuth(adminToken)
    );
    assertStatus(inactive, 200);
    const inactivePayload = (await parseTRPC(inactive)) as {
      data?: { active: boolean; pin: string | null; expiresAt: string | null; useCount: number };
    };
    assert.deepEqual(inactivePayload.data, {
      active: false,
      pin: null,
      expiresAt: null,
      useCount: 0,
    });

    const generatedResponse = await harness.trpcMutate(
      'enrollmentPin.generatePin',
      { classroomId },
      bearerAuth(adminToken)
    );
    assertStatus(generatedResponse, 200);
    const generatedPayload = (await parseTRPC(generatedResponse)) as {
      data?: { active: boolean; pin: string; expiresAt: string; useCount: number };
    };
    const generated = generatedPayload.data;
    assert.ok(generated);
    assert.equal(generated.active, true);
    assert.match(
      generated.pin,
      /^[23456789ABCDEFGHJKMNPQRSTVWXYZ]{4}-[23456789ABCDEFGHJKMNPQRSTVWXYZ]{4}$/u
    );
    const expiresInMs = Date.parse(generated.expiresAt) - Date.now();
    assert.ok(expiresInMs > 479 * 60_000 && expiresInMs <= 481 * 60_000);
    assert.equal(generated.useCount, 0);

    const rows = await db
      .select()
      .from(classroomEnrollmentPins)
      .where(eq(classroomEnrollmentPins.classroomId, classroomId));
    assert.equal(rows.length, 1);
    const row = rows[0];
    assert.ok(row);
    assert.match(row.pinHmac, /^[0-9a-f]{64}$/u);
    const normalized = generated.pin.replace('-', '');
    assert.equal(row.pinHmac.includes(normalized), false);
    assert.equal(row.pinCiphertext.includes(normalized), false);
    assert.equal(row.pinCiphertext.includes(generated.pin), false);

    const activeResponse = await harness.trpcQuery(
      'enrollmentPin.getActivePin',
      { classroomId },
      bearerAuth(adminToken)
    );
    assertStatus(activeResponse, 200);
    assert.equal(activeResponse.headers.get('cache-control'), 'no-store, max-age=0');
    const activePayload = (await parseTRPC(activeResponse)) as {
      data?: { active: boolean; pin: string | null };
    };
    assert.ok(activePayload.data);
    assert.equal(activePayload.data.active, true);
    assert.equal(activePayload.data.pin, generated.pin);

    const exchangeResponse = await fetch(`${harness.apiUrl}/api/enroll/pin/exchange`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ pin: generated.pin.toLowerCase().replace('-', ' ') }),
    });
    assert.equal(exchangeResponse.status, 200);
    assert.equal(exchangeResponse.headers.get('cache-control'), 'no-store, max-age=0');
    const exchangePayload = (await exchangeResponse.json()) as {
      success: boolean;
      classroomId: string;
      classroomName: string;
      enrollmentToken: string;
      expiresAt: string;
      captivePortalDomains: string[];
    };
    assert.equal(exchangePayload.success, true);
    assert.equal(exchangePayload.classroomId, classroomId);
    assert.equal(exchangePayload.classroomName, 'pin-classroom');
    assert.ok(exchangePayload.enrollmentToken.length > 20);
    const tokenTtlMs = Date.parse(exchangePayload.expiresAt) - Date.now();
    assert.ok(tokenTtlMs > 0 && tokenTtlMs <= 15 * 60_000 + 5000);
    assert.deepEqual(exchangePayload.captivePortalDomains, []);

    const [usedRow] = await db
      .select()
      .from(classroomEnrollmentPins)
      .where(eq(classroomEnrollmentPins.id, row.id));
    assert.ok(usedRow);
    assert.equal(usedRow.useCount, 1);
    assert.ok(usedRow.lastUsedAt);

    const revokedResponse = await harness.trpcMutate(
      'enrollmentPin.revokePin',
      { classroomId },
      bearerAuth(adminToken)
    );
    assertStatus(revokedResponse, 200);
    const revokedPayload = (await parseTRPC(revokedResponse)) as {
      data?: { active: boolean; pin: string | null };
    };
    assert.ok(revokedPayload.data);
    assert.equal(revokedPayload.data.active, false);
    assert.equal(revokedPayload.data.pin, null);

    const rejected = await fetch(`${harness.apiUrl}/api/enroll/pin/exchange`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ pin: generated.pin }),
    });
    assert.equal(rejected.status, 403);
    assert.deepEqual(await rejected.json(), {
      success: false,
      error: 'Invalid or expired enrollment PIN',
    });
  });

  void test('returns the same 403 response for malformed and unknown PINs', async () => {
    for (const pin of ['not-a-pin', 'A7K9-3M2I', 'A7K9-3M2P']) {
      const response = await fetch(`${harness.apiUrl}/api/enroll/pin/exchange`, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ pin }),
      });
      assert.equal(response.status, 403);
      assert.deepEqual(await response.json(), {
        success: false,
        error: 'Invalid or expired enrollment PIN',
      });
    }
  });

  void test('teacher receives FORBIDDEN from PIN management and reusable installer download', async () => {
    const email = uniqueEmail('pin-denied-teacher');
    const password = 'TeacherPassword123!';
    const created = await harness.trpcMutate(
      'users.create',
      {
        email,
        password,
        name: 'PIN Denied Teacher',
        role: 'teacher',
        groupIds: [],
      },
      bearerAuth(adminToken)
    );
    assertStatus(created, 200);
    const login = await harness.trpcMutate('auth.login', { email, password });
    assertStatus(login, 200);
    const loginPayload = (await parseTRPC(login)) as { data?: { accessToken?: string } };
    const teacherToken = loginPayload.data?.accessToken ?? '';
    assert.ok(teacherToken);

    for (const [method, procedure] of [
      ['GET', 'enrollmentPin.getActivePin'],
      ['POST', 'enrollmentPin.generatePin'],
      ['POST', 'enrollmentPin.revokePin'],
    ] as const) {
      const response =
        method === 'GET'
          ? await harness.trpcQuery(procedure, { classroomId }, bearerAuth(teacherToken))
          : await harness.trpcMutate(procedure, { classroomId }, bearerAuth(teacherToken));
      assert.equal(response.status, 403);
    }

    const installer = await harness.trpcMutate(
      'windowsOfflineInstaller.generate',
      { classroomId },
      bearerAuth(teacherToken)
    );
    assert.equal(installer.status, 403);
  });
});
