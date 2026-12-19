import { describe, test } from 'node:test';
import assert from 'node:assert';

import {
  emitScheduleChangeDelivery,
  resolveScheduleChangeDelivery,
} from '../src/services/schedule-change-delivery.service.js';

const noExpiredRules = (): Promise<string[]> => Promise.resolve([]);

await describe('Schedule Change Delivery service', async () => {
  await test('returns no classroom IDs when no boundary and no expired exemptions exist', async () => {
    const delivery = await resolveScheduleChangeDelivery(
      { now: new Date('2026-02-23T09:00:00Z') },
      {
        getClassroomIdsWithBoundaryAt: () => Promise.resolve([]),
        deleteExpiredMachineExemptions: () => Promise.resolve([]),
        expireTemporaryRules: noExpiredRules,
      }
    );

    assert.deepStrictEqual(delivery, {
      classroomIds: [],
      boundaryClassroomIds: [],
      expiredExemptionClassroomIds: [],
      expiredRuleGroupIds: [],
    });
  });

  await test('deduplicates classroom IDs present in schedule boundary and expired exemptions', async () => {
    const delivery = await resolveScheduleChangeDelivery(
      { now: new Date('2026-02-23T09:00:00Z') },
      {
        getClassroomIdsWithBoundaryAt: () => Promise.resolve(['classroom-a', 'classroom-b']),
        deleteExpiredMachineExemptions: () =>
          Promise.resolve(['classroom-b', 'classroom-c', 'classroom-c']),
        expireTemporaryRules: noExpiredRules,
      }
    );

    assert.deepStrictEqual(delivery.classroomIds, ['classroom-a', 'classroom-b', 'classroom-c']);
    assert.deepStrictEqual(delivery.boundaryClassroomIds, ['classroom-a', 'classroom-b']);
    assert.deepStrictEqual(delivery.expiredExemptionClassroomIds, ['classroom-b', 'classroom-c']);
    assert.deepStrictEqual(delivery.expiredRuleGroupIds, []);
  });

  await test('keeps separate counts for boundary and expired exemption sources', async () => {
    const delivery = await resolveScheduleChangeDelivery(
      { now: new Date('2026-02-23T09:00:00Z') },
      {
        getClassroomIdsWithBoundaryAt: () => Promise.resolve(['classroom-a', 'classroom-b']),
        deleteExpiredMachineExemptions: () => Promise.resolve(['classroom-b']),
        expireTemporaryRules: noExpiredRules,
      }
    );

    assert.strictEqual(delivery.classroomIds.length, 2);
    assert.strictEqual(delivery.boundaryClassroomIds.length, 2);
    assert.strictEqual(delivery.expiredExemptionClassroomIds.length, 1);
  });

  await test('returns deduplicated expired rule group IDs', async () => {
    const delivery = await resolveScheduleChangeDelivery(
      { now: new Date('2026-02-23T09:00:00Z') },
      {
        getClassroomIdsWithBoundaryAt: () => Promise.resolve([]),
        deleteExpiredMachineExemptions: () => Promise.resolve([]),
        expireTemporaryRules: () =>
          Promise.resolve(['group-a', 'group-b', 'group-a', '', 'group-b']),
      }
    );

    assert.deepStrictEqual(delivery.classroomIds, []);
    assert.deepStrictEqual(delivery.expiredRuleGroupIds, ['group-a', 'group-b']);
  });

  await test('emits each classroom once with the same now', () => {
    const now = new Date('2026-02-23T09:00:00Z');
    const emitted: { classroomId: string; now: Date }[] = [];

    emitScheduleChangeDelivery(
      {
        classroomIds: ['classroom-a', 'classroom-b', 'classroom-a'],
        boundaryClassroomIds: [],
        expiredExemptionClassroomIds: [],
        expiredRuleGroupIds: [],
      },
      (classroomId, emittedNow) => {
        emitted.push({ classroomId, now: emittedNow });
      },
      now
    );

    assert.deepStrictEqual(emitted, [
      { classroomId: 'classroom-a', now },
      { classroomId: 'classroom-b', now },
    ]);
  });

  await test('logs and continues when expired exemption cleanup fails', async () => {
    const warnings: { message: string; meta?: unknown }[] = [];

    const delivery = await resolveScheduleChangeDelivery(
      { now: new Date('2026-02-23T09:00:00Z') },
      {
        getClassroomIdsWithBoundaryAt: () => Promise.resolve(['classroom-a']),
        deleteExpiredMachineExemptions: () => Promise.reject(new Error('cleanup failed')),
        expireTemporaryRules: noExpiredRules,
        logger: {
          warn: (message, meta) => warnings.push({ message, meta }),
        },
      }
    );

    assert.deepStrictEqual(delivery, {
      classroomIds: ['classroom-a'],
      boundaryClassroomIds: ['classroom-a'],
      expiredExemptionClassroomIds: [],
      expiredRuleGroupIds: [],
    });
    assert.strictEqual(warnings.length, 1);
    assert.strictEqual(warnings[0]?.message, 'Failed to cleanup expired machine exemptions');
  });

  await test('logs and continues when temporary rule expiry fails', async () => {
    const warnings: { message: string; meta?: unknown }[] = [];

    const delivery = await resolveScheduleChangeDelivery(
      { now: new Date('2026-02-23T09:00:00Z') },
      {
        getClassroomIdsWithBoundaryAt: () => Promise.resolve(['classroom-a']),
        deleteExpiredMachineExemptions: () => Promise.resolve(['classroom-b']),
        expireTemporaryRules: () => Promise.reject(new Error('expiry failed')),
        logger: {
          warn: (message, meta) => warnings.push({ message, meta }),
        },
      }
    );

    assert.deepStrictEqual(delivery, {
      classroomIds: ['classroom-a', 'classroom-b'],
      boundaryClassroomIds: ['classroom-a'],
      expiredExemptionClassroomIds: ['classroom-b'],
      expiredRuleGroupIds: [],
    });
    assert.strictEqual(warnings.length, 1);
    assert.strictEqual(warnings[0]?.message, 'Failed to expire temporary whitelist rules');
  });
});
