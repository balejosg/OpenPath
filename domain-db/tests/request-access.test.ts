import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import type { RequestAccessUndo } from '@openpath/shared/schemas';
import {
  deleteReviewedRequests,
  evaluateRequestAccess,
  getRequestAccesses,
  getRequestOrigins,
  restoreRequestAccess,
  revokeRequestAccess,
  ruleReachesHost,
  setRequestAccessDuration,
  type AccessRuleRow,
} from '../src/request-access.js';
import { WhitelistRuleError } from '../src/whitelist-rules.js';
import { fakeExecutor, type FakeTraceEntry } from './helpers/fake-executor.js';

const now = new Date('2026-12-26T10:00:00Z');
const later = new Date('2026-12-26T11:00:00Z');
const muchLater = new Date('2026-12-26T13:00:00Z');
const earlier = new Date('2026-12-26T09:00:00Z');

function rule(overrides: Partial<AccessRuleRow> = {}): AccessRuleRow {
  return {
    type: 'whitelist',
    value: 'a.example.test',
    enabled: 1,
    expiresAt: null,
    boundGroupSource: null,
    ...overrides,
  };
}

function storedRule(overrides: Record<string, unknown> = {}): Record<string, unknown> {
  return {
    id: 'rule-1',
    groupId: 'group-1',
    comment: null,
    createdAt: earlier,
    boundClassroomId: null,
    restoreDisabled: false,
    ...rule(),
    ...overrides,
  };
}

const reviewed = {
  requestId: 'req-1',
  groupId: 'group-1',
  domain: 'a.example.test',
  resolvedBy: 'Teacher',
  now,
};

function setOf(entry: FakeTraceEntry | undefined): Record<string, unknown> {
  assert.ok(entry?.set);
  return entry.set as Record<string, unknown>;
}

function ruleError(code: string, message?: RegExp): (error: unknown) => boolean {
  return (error) =>
    error instanceof WhitelistRuleError &&
    error.code === code &&
    (message === undefined || message.test(error.message));
}

const none = { state: 'none', rules: [], expiresAt: null, untilClassEnds: false };

void describe('ruleReachesHost', () => {
  void test('reaches the rule domain and everything below it', () => {
    assert.equal(ruleReachesHost('example.test', 'example.test'), true);
    assert.equal(ruleReachesHost('a.example.test', 'Example.test'), true);
    assert.equal(ruleReachesHost('example.test', '*.example.test'), true);
    assert.equal(ruleReachesHost('badexample.test', 'example.test'), false);
    assert.equal(ruleReachesHost('example.test', 'a.example.test'), false);
  });
});

void describe('evaluateRequestAccess', () => {
  void test('reports none without a matching rule', () => {
    assert.deepEqual(evaluateRequestAccess('a.example.test', [], now), none);
    assert.deepEqual(
      evaluateRequestAccess('a.example.test', [rule({ value: 'other.test' })], now),
      none
    );
  });

  void test('reports a permanent access', () => {
    assert.deepEqual(evaluateRequestAccess('a.example.test', [rule()], now), {
      state: 'allowed',
      rules: ['a.example.test'],
      expiresAt: null,
      untilClassEnds: false,
    });
  });

  void test('reports a temporary access with its end', () => {
    assert.deepEqual(evaluateRequestAccess('a.example.test', [rule({ expiresAt: later })], now), {
      state: 'allowed',
      rules: ['a.example.test'],
      expiresAt: later.toISOString(),
      untilClassEnds: false,
    });
  });

  void test('lasts as long as the longest rule and lists the broadest first', () => {
    const access = evaluateRequestAccess(
      'a.example.test',
      [
        rule({ expiresAt: muchLater, boundGroupSource: 'manual' }),
        rule({ value: 'example.test', expiresAt: later }),
        rule({ value: '*.example.test', expiresAt: later }),
      ],
      now
    );

    assert.deepEqual(access.rules, ['*.example.test', 'example.test', 'a.example.test']);
    assert.equal(access.expiresAt, muchLater.toISOString());
    assert.equal(access.untilClassEnds, true);
  });

  void test('a permanent rule outlasts temporary ones', () => {
    const access = evaluateRequestAccess(
      'a.example.test',
      [
        rule({ expiresAt: muchLater, boundGroupSource: 'schedule' }),
        rule({ value: 'example.test' }),
      ],
      now
    );

    assert.equal(access.expiresAt, null);
    assert.equal(access.untilClassEnds, false);
  });

  void test('ignores expired and disabled rules', () => {
    assert.deepEqual(
      evaluateRequestAccess(
        'a.example.test',
        [rule({ expiresAt: earlier }), rule({ value: 'example.test', enabled: 0 })],
        now
      ),
      none
    );
    assert.deepEqual(
      evaluateRequestAccess('a.example.test', [rule({ expiresAt: now })], now),
      none
    );
  });

  void test('a blocking rule beats an allowing one', () => {
    assert.deepEqual(
      evaluateRequestAccess(
        'a.example.test',
        [rule(), rule({ type: 'blocked_subdomain', value: '*.example.test' })],
        now
      ),
      { state: 'blocked', rules: ['*.example.test'], expiresAt: null, untilClassEnds: false }
    );
  });

  void test('handles the local access rules', () => {
    for (const local of ['file://', 'localhost']) {
      assert.equal(evaluateRequestAccess(local, [rule({ value: local })], now).state, 'allowed');
      assert.equal(evaluateRequestAccess(local, [rule()], now).state, 'none');
    }
  });
});

void describe('getRequestAccesses', () => {
  void test('reads the rules of each group once', async () => {
    const { executor, fake } = fakeExecutor([[storedRule()], []]);

    const accesses = await getRequestAccesses(
      executor,
      [
        { id: 'req-1', groupId: 'group-1', domain: 'a.example.test' },
        { id: 'req-2', groupId: 'group-1', domain: 'b.example.test' },
        { id: 'req-3', groupId: 'group-2', domain: 'a.example.test' },
      ],
      now
    );

    assert.equal(fake.trace.length, 2);
    assert.equal(accesses.get('req-1')?.state, 'allowed');
    assert.equal(accesses.get('req-2')?.state, 'none');
    assert.equal(accesses.get('req-3')?.state, 'none');
  });
});

void describe('revokeRequestAccess', () => {
  void test('locks the rules, removes those in force and returns the undo data', async () => {
    const temporary = storedRule({
      comment: 'note',
      expiresAt: later,
      boundClassroomId: 'classroom-1',
      boundGroupSource: 'schedule',
    });
    const { executor, fake } = fakeExecutor([[temporary], [], [{ id: 'req-1' }]]);

    const undo = await revokeRequestAccess(executor, { ...reviewed, mode: 'remove_rules' });

    assert.deepEqual(undo, {
      removedRules: [
        {
          value: 'a.example.test',
          comment: 'note',
          expiresAt: later.toISOString(),
          boundClassroomId: 'classroom-1',
          boundGroupSource: 'schedule',
          restoreDisabled: false,
        },
      ],
      blockedHost: null,
      blockWasDisabled: false,
    });
    assert.equal(fake.trace[0]?.lockStrength, 'update');
    assert.equal(fake.trace[1]?.kind, 'delete');
    assert.equal(setOf(fake.trace[2]).status, 'rejected');
    assert.equal(setOf(fake.trace[2]).resolutionNote, 'Access removed (a.example.test)');
  });

  void test('a rule that was disabled before its approval is disabled again', async () => {
    const temporary = storedRule({ expiresAt: later, restoreDisabled: true });
    const { executor, fake } = fakeExecutor([
      [temporary],
      [],
      [{ groupId: 'group-1' }],
      [{ id: 'req-1' }],
    ]);

    const undo = await revokeRequestAccess(executor, { ...reviewed, mode: 'remove_rules' });

    assert.equal(undo.removedRules[0]?.restoreDisabled, true);
    assert.equal(setOf(fake.trace[2]).enabled, 0);
    assert.equal(setOf(fake.trace[2]).restoreDisabled, false);
    assert.equal(setOf(fake.trace[3]).status, 'rejected');
  });

  void test('block_host adds a blocking rule and keeps the others', async () => {
    const { executor, fake } = fakeExecutor([
      [storedRule({ value: 'example.test' })],
      [storedRule({ type: 'blocked_subdomain' })],
      [{ id: 'req-1' }],
    ]);

    const undo = await revokeRequestAccess(executor, { ...reviewed, mode: 'block_host' });

    assert.deepEqual(undo, {
      removedRules: [],
      blockedHost: 'a.example.test',
      blockWasDisabled: false,
    });
    assert.ok(fake.trace.every((entry) => entry.kind !== 'delete'));
    assert.equal(setOf(fake.trace[2]).resolutionNote, 'Blocked only a.example.test');
  });

  void test('block_host re-enables a disabled blocking rule', async () => {
    const { executor, fake } = fakeExecutor([
      [storedRule()],
      [],
      [storedRule({ type: 'blocked_subdomain', enabled: 0 })],
      [{ id: 'rule-2' }],
      [{ id: 'req-1' }],
    ]);

    const undo = await revokeRequestAccess(executor, { ...reviewed, mode: 'block_host' });

    assert.deepEqual(setOf(fake.trace[3]), { enabled: 1 });
    assert.equal(undo.blockWasDisabled, true);
  });

  void test('refuses to block local access', async () => {
    const { executor } = fakeExecutor([[storedRule({ value: 'localhost' })]]);

    await assert.rejects(
      revokeRequestAccess(executor, { ...reviewed, domain: 'localhost', mode: 'block_host' }),
      ruleError('BAD_REQUEST')
    );
  });

  void test('refuses a domain that is not allowed now', async () => {
    const { executor } = fakeExecutor([[storedRule({ expiresAt: earlier })]]);

    await assert.rejects(
      revokeRequestAccess(executor, { ...reviewed, mode: 'remove_rules' }),
      ruleError('CONFLICT', /no longer allowed/)
    );
  });

  void test('refuses a request that has not been reviewed', async () => {
    const { executor } = fakeExecutor([[storedRule()], [], []]);

    await assert.rejects(
      revokeRequestAccess(executor, { ...reviewed, mode: 'remove_rules' }),
      ruleError('CONFLICT', /not been reviewed/)
    );
  });
});

void describe('restoreRequestAccess', () => {
  const removed: RequestAccessUndo['removedRules'][number] = {
    value: 'a.example.test',
    comment: 'note',
    expiresAt: null,
    boundClassroomId: 'classroom-1',
    boundGroupSource: 'manual',
    restoreDisabled: true,
  };

  void test('rejects undo data that does not match the request', async () => {
    for (const undo of [
      { removedRules: [], blockedHost: 'other.test', blockWasDisabled: false },
      {
        removedRules: [{ ...removed, value: 'other.test' }],
        blockedHost: null,
        blockWasDisabled: false,
      },
    ]) {
      const { executor, fake } = fakeExecutor([]);
      await assert.rejects(
        restoreRequestAccess(executor, { ...reviewed, undo }),
        ruleError('BAD_REQUEST')
      );
      assert.equal(fake.trace.length, 0);
    }
  });

  void test('removes the blocking rule it added', async () => {
    const { executor, fake } = fakeExecutor([[{ id: 'rule-2' }], [{ id: 'req-1' }]]);

    const result = await restoreRequestAccess(executor, {
      ...reviewed,
      undo: { removedRules: [], blockedHost: 'a.example.test', blockWasDisabled: false },
    });

    assert.deepEqual(result, { restored: true });
    assert.equal(fake.trace[0]?.kind, 'delete');
    assert.equal(setOf(fake.trace[1]).status, 'approved');
    assert.equal(setOf(fake.trace[1]).resolutionNote, 'Access restored');
  });

  void test('disables again a blocking rule that was there disabled', async () => {
    const { executor, fake } = fakeExecutor([[{ id: 'rule-2' }], [{ id: 'req-1' }]]);

    const result = await restoreRequestAccess(executor, {
      ...reviewed,
      undo: { removedRules: [], blockedHost: 'a.example.test', blockWasDisabled: true },
    });

    assert.deepEqual(result, { restored: true });
    assert.deepEqual(setOf(fake.trace[0]), { enabled: 0 });
    assert.ok(fake.trace.every((entry) => entry.kind !== 'delete'));
  });

  void test('drops binding and restore flag from a permanent rule', async () => {
    const { executor, fake } = fakeExecutor([[{ id: 'rule-1' }], [{ id: 'req-1' }]]);

    await restoreRequestAccess(executor, {
      ...reviewed,
      undo: { removedRules: [removed], blockedHost: null, blockWasDisabled: false },
    });

    const [values] = fake.trace[0]?.values as Record<string, unknown>[];
    assert.equal(values?.expiresAt, null);
    assert.equal(values.boundClassroomId, null);
    assert.equal(values.boundGroupSource, null);
    assert.equal(values.restoreDisabled, false);
    assert.equal(values.comment, 'note');
  });

  void test('leaves out a temporary rule that has expired meanwhile', async () => {
    const { executor, fake } = fakeExecutor([]);

    const result = await restoreRequestAccess(executor, {
      ...reviewed,
      undo: {
        removedRules: [{ ...removed, expiresAt: earlier.toISOString() }],
        blockedHost: null,
        blockWasDisabled: false,
      },
    });

    assert.deepEqual(result, { restored: false });
    assert.equal(fake.trace.length, 0);
  });

  void test('records nothing when the rule already exists again', async () => {
    const { executor, fake } = fakeExecutor([[]]);

    const result = await restoreRequestAccess(executor, {
      ...reviewed,
      undo: { removedRules: [removed], blockedHost: null, blockWasDisabled: false },
    });

    assert.deepEqual(result, { restored: false });
    assert.equal(fake.trace.length, 1);
  });
});

void describe('setRequestAccessDuration', () => {
  void test('binds every allowing rule to the new end', async () => {
    const { executor, fake } = fakeExecutor([[storedRule()], [], [{ id: 'req-1' }]]);

    await setRequestAccessDuration(executor, {
      ...reviewed,
      bounds: { expiresAt: later, boundClassroomId: null, boundGroupSource: null },
      note: 'Temporary until 12:00',
    });

    assert.deepEqual(setOf(fake.trace[1]), {
      expiresAt: later,
      boundClassroomId: null,
      boundGroupSource: null,
    });
    assert.equal(setOf(fake.trace[2]).resolutionNote, 'Temporary until 12:00');
  });

  void test('clears the restore flag when the access becomes permanent', async () => {
    const { executor, fake } = fakeExecutor([
      [storedRule({ expiresAt: later, restoreDisabled: true })],
      [],
      [{ id: 'req-1' }],
    ]);

    await setRequestAccessDuration(executor, {
      ...reviewed,
      bounds: null,
      note: 'Made permanent',
    });

    assert.deepEqual(setOf(fake.trace[1]), {
      expiresAt: null,
      boundClassroomId: null,
      boundGroupSource: null,
      restoreDisabled: false,
    });
  });

  void test('refuses a blocked domain', async () => {
    const { executor } = fakeExecutor([[storedRule(), storedRule({ type: 'blocked_subdomain' })]]);

    await assert.rejects(
      setRequestAccessDuration(executor, { ...reviewed, bounds: null, note: 'Made permanent' }),
      ruleError('CONFLICT')
    );
  });
});

void describe('request history', () => {
  void test('returns the group and the machine of each request', async () => {
    const origins = [
      { groupId: 'group-1', machineHostname: 'pc-1' },
      { groupId: 'group-1', machineHostname: null },
    ];
    const { executor } = fakeExecutor([origins]);

    assert.deepEqual(await getRequestOrigins(executor, ['req-1', 'req-2']), origins);
  });

  void test('counts the deleted requests', async () => {
    const { executor, fake } = fakeExecutor([[{ id: 'req-1' }]]);

    assert.equal(await deleteReviewedRequests(executor, ['req-1', 'req-2']), 1);
    assert.equal(fake.trace[0]?.kind, 'delete');
  });

  void test('does nothing without ids', async () => {
    const { executor, fake } = fakeExecutor([]);

    assert.deepEqual(await getRequestOrigins(executor, []), []);
    assert.equal(await deleteReviewedRequests(executor, []), 0);
    assert.equal(fake.trace.length, 0);
  });
});
