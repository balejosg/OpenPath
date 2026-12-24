import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  ConfigPosture,
  CONFIG_POSTURE_KEYS,
  MachineClientConfigResponseSchema,
  MachineVmInternetConfigSchema,
  VM_INTERNET_POSTURES,
} from '../src/index.js';

void describe('VM internet contracts', () => {
  void test('accepts a machine config with or without an expiry', () => {
    for (const config of [
      { blocked: true, allowedUntil: null },
      { blocked: false, allowedUntil: '2026-12-24T10:00:00.000Z' },
    ]) {
      assert.deepEqual(MachineVmInternetConfigSchema.parse(config), config);
    }
  });

  void test('rejects incomplete or malformed machine config', () => {
    for (const config of [
      {},
      { blocked: true },
      { blocked: 'true', allowedUntil: null },
      { blocked: true, allowedUntil: 'tomorrow' },
    ]) {
      assert.equal(MachineVmInternetConfigSchema.safeParse(config).success, false);
    }
  });

  void test('client config carries vmInternet and stays valid without it', () => {
    const base = { success: true, captivePortalDomains: [] };
    const vmInternet = { blocked: true, allowedUntil: null };
    assert.deepEqual(
      MachineClientConfigResponseSchema.parse({ ...base, vmInternet }).vmInternet,
      vmInternet
    );
    assert.equal(MachineClientConfigResponseSchema.parse(base).vmInternet, undefined);
  });

  void test('vmInternet is an allowlisted posture key with a closed vocabulary', () => {
    assert.ok((CONFIG_POSTURE_KEYS as readonly string[]).includes('vmInternet'));
    assert.deepEqual(ConfigPosture.parse({ vmInternet: 'pending' }), { vmInternet: 'pending' });
    assert.deepEqual(
      [...VM_INTERNET_POSTURES],
      ['blocked', 'allowed', 'none', 'pending', 'failed']
    );
  });
});
