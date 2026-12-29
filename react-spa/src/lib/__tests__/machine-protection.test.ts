import { describe, expect, it } from 'vitest';
import { classifyMachineProtection, type MachineHealthLike } from '../machine-protection';

const health = (overrides: Partial<MachineHealthLike> = {}): MachineHealthLike => ({
  status: 'HEALTHY',
  reasonCodes: [],
  firewallActive: true,
  dnsResolving: true,
  ...overrides,
});

const PROGRAM_CODES = [
  'appcontrol_edition_not_enforced',
  'appcontrol_runtime_arbitrary_exe_allowed',
  'appcontrol_appidsvc_not_running',
  'appcontrol_filter_driver_not_running',
  'appcontrol_effective_policy_absent',
];

describe('classifyMachineProtection', () => {
  it('returns unverified without a report', () => {
    expect(classifyMachineProtection(null)).toEqual({ state: 'unverified' });
    expect(classifyMachineProtection(undefined)).toEqual({ state: 'unverified' });
  });

  it('reports filter-off when fail_open_activated is present, even on HEALTHY', () => {
    expect(
      classifyMachineProtection(
        health({ status: 'FAIL_OPEN', reasonCodes: ['fail_open_activated'] })
      )
    ).toEqual({ state: 'unprotected', reason: 'filter-off' });
    expect(classifyMachineProtection(health({ reasonCodes: ['fail_open_activated'] }))).toEqual({
      state: 'unprotected',
      reason: 'filter-off',
    });
  });

  it('keeps FAIL_OPEN without that code unverified, even with program codes', () => {
    expect(classifyMachineProtection(health({ status: 'FAIL_OPEN' }))).toEqual({
      state: 'unverified',
    });
    expect(
      classifyMachineProtection(
        health({ status: 'FAIL_OPEN', reasonCodes: ['appcontrol_edition_not_enforced'] })
      )
    ).toEqual({ state: 'unverified' });
  });

  it.each(PROGRAM_CODES)('reports programs-open for %s', (code) => {
    expect(classifyMachineProtection(health({ reasonCodes: [code] }))).toEqual({
      state: 'unprotected',
      reason: 'programs-open',
    });
  });

  it('reports files-check-failed for TAMPERED unless a red code wins first', () => {
    expect(classifyMachineProtection(health({ status: 'TAMPERED' }))).toEqual({
      state: 'unprotected',
      reason: 'files-check-failed',
    });
    expect(
      classifyMachineProtection(
        health({ status: 'TAMPERED', reasonCodes: ['appcontrol_effective_policy_absent'] })
      )
    ).toEqual({ state: 'unprotected', reason: 'programs-open' });
  });

  it('keeps HEALTHY with firewall or DNS false unverified, and allows null', () => {
    expect(classifyMachineProtection(health({ firewallActive: false }))).toEqual({
      state: 'unverified',
    });
    expect(classifyMachineProtection(health({ dnsResolving: false }))).toEqual({
      state: 'unverified',
    });
    expect(classifyMachineProtection(health({ firewallActive: null, dnsResolving: null }))).toEqual(
      { state: 'checked' }
    );
  });

  it.each(['CRITICAL', 'DEGRADED', 'PROTECTED', 'STALE_FAILSAFE'])(
    'keeps %s without codes unverified',
    (status) => {
      expect(classifyMachineProtection(health({ status }))).toEqual({ state: 'unverified' });
    }
  );

  it('treats other codes, including appcontrol_running_apps_not_closed, as checked on HEALTHY', () => {
    expect(
      classifyMachineProtection(health({ reasonCodes: ['appcontrol_running_apps_not_closed'] }))
    ).toEqual({ state: 'checked' });
    expect(classifyMachineProtection(health({ reasonCodes: ['some_future_code'] }))).toEqual({
      state: 'checked',
    });
  });

  it('keeps unknown statuses unverified', () => {
    expect(classifyMachineProtection(health({ status: 'SOMETHING_ELSE' }))).toEqual({
      state: 'unverified',
    });
  });
});
