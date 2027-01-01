import { describe, it } from 'node:test';
import assert from 'node:assert';
import {
  deriveMachineDecommissionState,
  MachineClientConfigResponseSchema,
  MachineDecommissionAckInputSchema,
  MachineDecommissionDirectiveSchema,
  MachineDecommissionStatusSchema,
} from '../src/machine-decommission.js';

const COMMAND_ID = '3f2b8c1e-5d4a-4e6f-9a7b-1c2d3e4f5a6b';
const NONE = { commandId: null, startedAt: null, failedAt: null };

describe('deriveMachineDecommissionState', () => {
  it('returns null without a command', () => {
    assert.strictEqual(deriveMachineDecommissionState(NONE), null);
  });

  it('returns pending when only a command exists', () => {
    assert.strictEqual(
      deriveMachineDecommissionState({ ...NONE, commandId: COMMAND_ID }),
      'pending'
    );
  });

  it('returns started once started', () => {
    assert.strictEqual(
      deriveMachineDecommissionState({
        commandId: COMMAND_ID,
        startedAt: new Date(),
        failedAt: null,
      }),
      'started'
    );
  });

  it('returns failed, even when startedAt is also set', () => {
    assert.strictEqual(
      deriveMachineDecommissionState({
        commandId: COMMAND_ID,
        startedAt: new Date(),
        failedAt: new Date(),
      }),
      'failed'
    );
  });
});

describe('MachineDecommissionAckInputSchema', () => {
  it('accepts started and completed with only commandId and phase', () => {
    assert.ok(
      MachineDecommissionAckInputSchema.safeParse({ commandId: COMMAND_ID, phase: 'started' })
        .success
    );
    assert.ok(
      MachineDecommissionAckInputSchema.safeParse({ commandId: COMMAND_ID, phase: 'completed' })
        .success
    );
  });

  it('rejects a non-UUID commandId', () => {
    assert.ok(
      !MachineDecommissionAckInputSchema.safeParse({ commandId: 'nope', phase: 'started' }).success
    );
  });

  it('rejects an unknown phase', () => {
    assert.ok(
      !MachineDecommissionAckInputSchema.safeParse({ commandId: COMMAND_ID, phase: 'done' }).success
    );
  });

  it('rejects an error longer than 500 characters', () => {
    const base = { commandId: COMMAND_ID, phase: 'failed', attempt: 1, final: false };
    assert.ok(
      MachineDecommissionAckInputSchema.safeParse({ ...base, error: 'x'.repeat(500) }).success
    );
    assert.ok(
      !MachineDecommissionAckInputSchema.safeParse({ ...base, error: 'x'.repeat(501) }).success
    );
  });

  it('requires attempt and final for failed', () => {
    const base = { commandId: COMMAND_ID, phase: 'failed' };
    assert.ok(!MachineDecommissionAckInputSchema.safeParse(base).success);
    assert.ok(!MachineDecommissionAckInputSchema.safeParse({ ...base, attempt: 1 }).success);
    assert.ok(!MachineDecommissionAckInputSchema.safeParse({ ...base, final: true }).success);
    assert.ok(
      MachineDecommissionAckInputSchema.safeParse({ ...base, attempt: 5, final: true }).success
    );
  });

  it('rejects attempt outside 1..5', () => {
    const base = { commandId: COMMAND_ID, phase: 'failed', final: false };
    assert.ok(!MachineDecommissionAckInputSchema.safeParse({ ...base, attempt: 0 }).success);
    assert.ok(!MachineDecommissionAckInputSchema.safeParse({ ...base, attempt: 6 }).success);
  });
});

describe('MachineDecommissionDirectiveSchema and status', () => {
  it('validates the directive commandId', () => {
    assert.ok(MachineDecommissionDirectiveSchema.safeParse({ commandId: COMMAND_ID }).success);
    assert.ok(!MachineDecommissionDirectiveSchema.safeParse({ commandId: 'x' }).success);
  });

  it('validates a status payload', () => {
    const iso = new Date().toISOString();
    assert.ok(
      MachineDecommissionStatusSchema.safeParse({
        state: 'failed',
        requestedAt: iso,
        startedAt: iso,
        attempt: 5,
        failedAt: iso,
        lastError: 'boom',
      }).success
    );
    assert.ok(
      !MachineDecommissionStatusSchema.safeParse({
        state: 'weird',
        requestedAt: iso,
        startedAt: null,
        attempt: null,
        failedAt: null,
        lastError: null,
      }).success
    );
  });
});

describe('MachineClientConfigResponseSchema', () => {
  it('accepts a response without decommission', () => {
    assert.ok(
      MachineClientConfigResponseSchema.safeParse({
        success: true,
        captivePortalDomains: ['a.example.com'],
      }).success
    );
  });

  it('accepts a response with a decommission directive', () => {
    assert.ok(
      MachineClientConfigResponseSchema.safeParse({
        success: true,
        captivePortalDomains: [],
        decommission: { commandId: COMMAND_ID },
      }).success
    );
  });

  it('rejects a non-UUID decommission commandId', () => {
    assert.ok(
      !MachineClientConfigResponseSchema.safeParse({
        success: true,
        captivePortalDomains: [],
        decommission: { commandId: 'not-a-uuid' },
      }).success
    );
  });

  it('accepts optional branding with a name, icon path or null', () => {
    assert.deepEqual(
      MachineClientConfigResponseSchema.parse({
        success: true,
        captivePortalDomains: [],
        branding: { name: 'Example School', iconPath: '/brand/example.ico' },
      }).branding,
      { name: 'Example School', iconPath: '/brand/example.ico' }
    );
    assert.deepEqual(
      MachineClientConfigResponseSchema.parse({
        success: true,
        captivePortalDomains: [],
        branding: { name: 'Example School' },
      }).branding,
      { name: 'Example School' }
    );
    assert.deepEqual(
      MachineClientConfigResponseSchema.parse({
        success: true,
        captivePortalDomains: [],
        branding: { name: null, iconPath: null },
      }).branding,
      { name: null, iconPath: null }
    );
    assert.deepEqual(
      MachineClientConfigResponseSchema.parse({
        success: true,
        captivePortalDomains: [],
        branding: { name: null },
      }).branding,
      { name: null }
    );
  });

  it('accepts a response without branding', () => {
    assert.equal(
      MachineClientConfigResponseSchema.parse({
        success: true,
        captivePortalDomains: [],
      }).branding,
      undefined
    );
  });
});
