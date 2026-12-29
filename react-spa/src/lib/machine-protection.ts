import type { ProductI18nKey } from '../i18n/product-i18n';

export interface MachineHealthLike {
  status: string;
  reasonCodes: readonly string[];
  firewallActive: boolean | null;
  dnsResolving: boolean | null;
}

export type MachineProtectionReason = 'filter-off' | 'programs-open' | 'files-check-failed';

export const MACHINE_PROTECTION_REASON_ORDER: readonly MachineProtectionReason[] = [
  'filter-off',
  'programs-open',
  'files-check-failed',
];

export type MachineProtection =
  | { state: 'unprotected'; reason: MachineProtectionReason }
  | { state: 'checked' }
  | { state: 'unverified' };

const PROGRAM_OPEN_CODES = new Set([
  'appcontrol_edition_not_enforced',
  'appcontrol_runtime_arbitrary_exe_allowed',
  'appcontrol_appidsvc_not_running',
  'appcontrol_filter_driver_not_running',
  'appcontrol_effective_policy_absent',
]);

/**
 * Classifies a machine's latest useful health report. Only proofs of a failure
 * turn red; anything else without a healthy watchdog stays unverified.
 */
export function classifyMachineProtection(
  health: MachineHealthLike | null | undefined
): MachineProtection {
  if (!health) return { state: 'unverified' };
  const codes = health.reasonCodes;

  if (codes.includes('fail_open_activated')) {
    return { state: 'unprotected', reason: 'filter-off' };
  }
  if (health.status === 'FAIL_OPEN') {
    return { state: 'unverified' };
  }
  if (codes.some((code) => PROGRAM_OPEN_CODES.has(code))) {
    return { state: 'unprotected', reason: 'programs-open' };
  }
  if (health.status === 'TAMPERED') {
    return { state: 'unprotected', reason: 'files-check-failed' };
  }
  if (health.status === 'HEALTHY') {
    if (health.firewallActive === false || health.dnsResolving === false) {
      return { state: 'unverified' };
    }
    return { state: 'checked' };
  }
  return { state: 'unverified' };
}

export function machineProtectionReasonKey(reason: MachineProtectionReason): ProductI18nKey {
  switch (reason) {
    case 'filter-off':
      return 'machineProtection.reason.filterOff';
    case 'programs-open':
      return 'machineProtection.reason.programsOpen';
    case 'files-check-failed':
      return 'machineProtection.reason.filesCheckFailed';
  }
}
