import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  EnrollmentPinError,
  createEnrollmentPinService,
  type ClassroomEnrollmentPinState,
  type EnrollmentPinClassroom,
  type EnrollmentPinRepository,
  type EnrollmentPinRow,
  type InsertEnrollmentPinInput,
} from '../src/services/enrollment-pin.service.js';

const adminUser = {
  sub: 'admin-1',
  email: 'admin@example.test',
  name: 'Admin',
  roles: [{ role: 'admin' as const, groupIds: [] }],
  type: 'access' as const,
};

const teacherUser = {
  sub: 'teacher-1',
  email: 'teacher@example.test',
  name: 'Teacher',
  roles: [{ role: 'teacher' as const, groupIds: ['group-1'] }],
  type: 'access' as const,
};

const SECRET = 'enrollment-pin-service-test-secret';

function createInMemoryRepository(): EnrollmentPinRepository & {
  rows: EnrollmentPinRow[];
  classrooms: Map<
    string,
    { id: string; name: string; displayName: string; captivePortalDomains: string[] | null }
  >;
} {
  const rows: EnrollmentPinRow[] = [];
  const classrooms = new Map([
    [
      'classroom-1',
      {
        id: 'classroom-1',
        name: 'lab-north',
        displayName: 'Lab North',
        captivePortalDomains: ['login.example.test'],
      },
    ],
  ]);
  let sequence = 0;
  return {
    rows,
    classrooms,
    findClassroom(classroomId: string): Promise<EnrollmentPinClassroom | null> {
      return Promise.resolve(classrooms.get(classroomId) ?? null);
    },
    findActiveByClassroom(classroomId: string, now: Date): Promise<EnrollmentPinRow | null> {
      return Promise.resolve(
        rows
          .filter(
            (row) =>
              row.classroomId === classroomId &&
              row.revokedAt === null &&
              row.expiresAt.getTime() > now.getTime()
          )
          .sort((left, right) => right.createdAt.getTime() - left.createdAt.getTime())[0] ?? null
      );
    },
    findByHmac(pinHmac: string): Promise<EnrollmentPinRow | null> {
      return Promise.resolve(rows.find((row) => row.pinHmac === pinHmac) ?? null);
    },
    revokeActiveForClassroom(classroomId: string, now: Date): Promise<number> {
      let revoked = 0;
      for (const row of rows) {
        if (row.classroomId === classroomId && row.revokedAt === null) {
          row.revokedAt = now;
          revoked += 1;
        }
      }
      return Promise.resolve(revoked);
    },
    insertPin(input: InsertEnrollmentPinInput): Promise<EnrollmentPinRow> {
      sequence += 1;
      const row: EnrollmentPinRow = {
        id: `pin-${String(sequence)}`,
        classroomId: input.classroomId,
        pinHmac: input.pinHmac,
        pinCiphertext: input.pinCiphertext,
        createdBy: input.createdBy,
        expiresAt: input.expiresAt,
        revokedAt: null,
        useCount: 0,
        lastUsedAt: null,
        createdAt: new Date('2026-01-01T00:00:00.000Z'),
      };
      rows.push(row);
      return Promise.resolve(row);
    },
    markPinUsed(id: string, now: Date): Promise<EnrollmentPinRow | null> {
      const row = rows.find((candidate) => candidate.id === id);
      if (!row) return Promise.resolve(null);
      if (row.revokedAt !== null || row.expiresAt.getTime() <= now.getTime()) {
        return Promise.resolve(null);
      }
      row.useCount += 1;
      row.lastUsedAt = now;
      return Promise.resolve(row);
    },
    deleteExpiredOrRevoked(now: Date): Promise<number> {
      const before = rows.length;
      for (let index = rows.length - 1; index >= 0; index -= 1) {
        const row = rows[index];
        if (row && (row.revokedAt !== null || row.expiresAt.getTime() <= now.getTime())) {
          rows.splice(index, 1);
        }
      }
      return Promise.resolve(before - rows.length);
    },
  };
}

void describe('enrollment PIN service', () => {
  void test('rejects non-admin users before touching repository state', async () => {
    const repository = createInMemoryRepository();
    let touched = false;
    const guarded: EnrollmentPinRepository = {
      ...repository,
      findClassroom: (): Promise<EnrollmentPinClassroom | null> => {
        touched = true;
        return Promise.resolve(null);
      },
    };
    const service = createEnrollmentPinService({
      repository: guarded,
      secret: SECRET,
    });

    const actions: (() => Promise<ClassroomEnrollmentPinState>)[] = [
      (): Promise<ClassroomEnrollmentPinState> =>
        service.getActiveClassroomPin({ classroomId: 'classroom-1', user: teacherUser }),
      (): Promise<ClassroomEnrollmentPinState> =>
        service.issueClassroomPin({ classroomId: 'classroom-1', user: teacherUser }),
      (): Promise<ClassroomEnrollmentPinState> =>
        service.revokeClassroomPin({ classroomId: 'classroom-1', user: teacherUser }),
    ];
    for (const action of actions) {
      await assert.rejects(
        action,
        (error: unknown) => error instanceof EnrollmentPinError && error.code === 'FORBIDDEN'
      );
    }
    assert.equal(touched, false);
  });

  void test('issues, reads, regenerates, and revokes a single active classroom PIN', async () => {
    const repository = createInMemoryRepository();
    let currentTime = new Date('2026-01-01T12:00:00.000Z');
    let issuedPin = 'AAAA-AAAA';
    const service = createEnrollmentPinService({
      repository,
      now: () => new Date(currentTime),
      secret: SECRET,
      generatePin: () => issuedPin.replace('-', ''),
    });

    assert.deepEqual(
      await service.getActiveClassroomPin({ classroomId: 'classroom-1', user: adminUser }),
      { active: false, pin: null, expiresAt: null, useCount: 0 }
    );

    const first = await service.issueClassroomPin({
      classroomId: 'classroom-1',
      user: adminUser,
    });
    assert.equal(first.active, true);
    assert.equal(first.pin, 'AAAA-AAAA');
    assert.equal(first.expiresAt, '2026-01-01T20:00:00.000Z');
    assert.equal(first.useCount, 0);
    assert.equal(repository.rows[0]?.pinCiphertext.includes('AAAA'), false);

    const active = await service.getActiveClassroomPin({
      classroomId: 'classroom-1',
      user: adminUser,
    });
    assert.equal(active.pin, 'AAAA-AAAA');

    issuedPin = 'BBBB-BBBB';
    currentTime = new Date('2026-01-01T12:30:00.000Z');
    const second = await service.issueClassroomPin({
      classroomId: 'classroom-1',
      user: adminUser,
    });
    assert.equal(second.pin, 'BBBB-BBBB');
    assert.equal(repository.rows.length, 2);
    assert.ok(repository.rows[0].revokedAt !== null);

    const revoked = await service.revokeClassroomPin({
      classroomId: 'classroom-1',
      user: adminUser,
    });
    assert.equal(revoked.active, false);
    assert.equal(
      (await service.getActiveClassroomPin({ classroomId: 'classroom-1', user: adminUser })).active,
      false
    );
  });

  void test('exchanges an active PIN for a classroom-scoped token capped at 15 minutes', async () => {
    const repository = createInMemoryRepository();
    let currentTime = new Date('2026-01-01T12:00:00.000Z');
    const tokenTtls: number[] = [];
    const service = createEnrollmentPinService({
      repository,
      now: () => new Date(currentTime),
      secret: SECRET,
      generatePin: () => 'A7K93M2P',
      issueEnrollmentToken: (classroomId, expiresInSeconds) => {
        tokenTtls.push(expiresInSeconds);
        return {
          enrollmentToken: `token-${classroomId}`,
          expiresAt: new Date(currentTime.getTime() + expiresInSeconds * 1000).toISOString(),
        };
      },
    });

    const issued = await service.issueClassroomPin({
      classroomId: 'classroom-1',
      user: adminUser,
    });
    assert.equal(issued.pin, 'A7K9-3M2P');

    const exchanged = await service.exchangeEnrollmentPin({ pin: 'a7k9 3m2p' });
    assert.deepEqual(exchanged, {
      ok: true,
      data: {
        classroomId: 'classroom-1',
        classroomName: 'lab-north',
        enrollmentToken: 'token-classroom-1',
        expiresAt: '2026-01-01T12:15:00.000Z',
        captivePortalDomains: ['login.example.test'],
      },
    });
    assert.deepEqual(tokenTtls, [15 * 60]);

    // Move close to expiry: the token lifetime is capped by remaining PIN time.
    currentTime = new Date('2026-01-01T19:55:00.000Z');
    const exchangedNearExpiry = await service.exchangeEnrollmentPin({ pin: 'A7K9-3M2P' });
    assert.equal(exchangedNearExpiry.ok, true);
    assert.equal(tokenTtls.at(-1), 300);
  });

  void test('returns the same invalid result for unknown, expired, and revoked PINs', async () => {
    const repository = createInMemoryRepository();
    let currentTime = new Date('2026-01-01T12:00:00.000Z');
    const service = createEnrollmentPinService({
      repository,
      now: () => new Date(currentTime),
      secret: SECRET,
      generatePin: () => 'A7K93M2P',
      issueEnrollmentToken: () => ({
        enrollmentToken: 'token',
        expiresAt: new Date(currentTime.getTime() + 60_000).toISOString(),
      }),
    });

    assert.deepEqual(await service.exchangeEnrollmentPin({ pin: 'ZZZZ-ZZZZ' }), {
      ok: false,
      error: { code: 'INVALID_OR_EXPIRED', message: 'Invalid or expired enrollment PIN' },
    });

    await service.issueClassroomPin({ classroomId: 'classroom-1', user: adminUser });
    await service.revokeClassroomPin({ classroomId: 'classroom-1', user: adminUser });
    assert.deepEqual(await service.exchangeEnrollmentPin({ pin: 'A7K9-3M2P' }), {
      ok: false,
      error: { code: 'INVALID_OR_EXPIRED', message: 'Invalid or expired enrollment PIN' },
    });

    repository.rows.length = 0;
    currentTime = new Date('2026-01-01T20:00:00.000Z');
    const secondService = createEnrollmentPinService({
      repository,
      now: () => new Date(currentTime),
      secret: SECRET,
      generatePin: () => 'BBBB-BBBB',
    });
    const issueTime = new Date('2026-01-01T11:59:00.000Z');
    const expiredService = createEnrollmentPinService({
      repository,
      now: () => issueTime,
      secret: SECRET,
      generatePin: () => 'BBBBBBBB',
    });
    await expiredService.issueClassroomPin({ classroomId: 'classroom-1', user: adminUser });
    assert.deepEqual(await secondService.exchangeEnrollmentPin({ pin: 'BBBB-BBBB' }), {
      ok: false,
      error: { code: 'INVALID_OR_EXPIRED', message: 'Invalid or expired enrollment PIN' },
    });
  });

  void test('cleans up expired and revoked PIN rows', async () => {
    const repository = createInMemoryRepository();
    const currentTime = new Date('2026-01-01T12:00:00.000Z');
    const service = createEnrollmentPinService({
      repository,
      now: () => new Date(currentTime),
      secret: SECRET,
      generatePin: () => 'A7K93M2P',
    });
    await service.issueClassroomPin({ classroomId: 'classroom-1', user: adminUser });
    await service.revokeClassroomPin({ classroomId: 'classroom-1', user: adminUser });
    assert.equal(await service.cleanupExpiredClassroomPins(), 1);
    assert.equal(repository.rows.length, 0);
  });
});
