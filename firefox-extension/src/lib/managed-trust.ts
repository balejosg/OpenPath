export interface PolicySnapshot {
  policyVersion: string;
  policyActive: boolean;
  disabled: boolean;
  failOpen: boolean;
  captivePortalActive: boolean;
  embeddedOnlyGuardDisabled: boolean;
  blockedPaths: string[];
  allowedPaths: string[];
  blockedSubdomains: string[];
  loopbackDecision: 'allowed' | 'blocked';
  localContentDecision: 'allowed' | 'blocked';
  embeddedOnlyDomains: string[];
  captivePortalDomains: string[];
}

export interface SignedPolicyPayload extends PolicySnapshot {
  schemaVersion: 1;
  seq: number;
  issuedAt: string;
  expiresAt: string;
}

export interface SignedPolicyEnvelope {
  schemaVersion: 1;
  alg: 'ES256';
  keyId: string;
  payloadB64Url: string;
  signatureB64Url: string;
}

export interface ManagedTrustConfig {
  schemaVersion: 1;
  managed: true;
  killSwitch: boolean;
  keyId: string;
  publicKey: string;
  nativeHostExpected: boolean;
  startupPolicy: PolicySnapshot;
}

function asStringArray(value: unknown): string[] {
  if (!Array.isArray(value)) {
    return [];
  }
  return value.filter((item): item is string => typeof item === 'string' && item.trim().length > 0);
}

function asDecision(value: unknown, fallback: 'allowed' | 'blocked'): 'allowed' | 'blocked' {
  return value === 'allowed' || value === 'blocked' ? value : fallback;
}

export function parsePolicySnapshot(raw: unknown): PolicySnapshot | null {
  if (!raw || typeof raw !== 'object') {
    return null;
  }
  const obj = raw as Record<string, unknown>;
  const policyVersion = typeof obj.policyVersion === 'string' ? obj.policyVersion.trim() : '';
  const policyActive = obj.policyActive === true;
  return {
    policyVersion,
    policyActive,
    disabled: obj.disabled === true,
    failOpen: obj.failOpen === true,
    captivePortalActive: obj.captivePortalActive === true,
    embeddedOnlyGuardDisabled: obj.embeddedOnlyGuardDisabled === true,
    blockedPaths: asStringArray(obj.blockedPaths),
    allowedPaths: asStringArray(obj.allowedPaths),
    blockedSubdomains: asStringArray(obj.blockedSubdomains),
    loopbackDecision: asDecision(obj.loopbackDecision, policyActive ? 'blocked' : 'allowed'),
    localContentDecision: asDecision(
      obj.localContentDecision,
      policyActive ? 'blocked' : 'allowed'
    ),
    embeddedOnlyDomains: asStringArray(obj.embeddedOnlyDomains),
    captivePortalDomains: asStringArray(obj.captivePortalDomains).map((host) =>
      host.trim().replace(/\.$/, '').toLowerCase()
    ),
  };
}

export function parseManagedTrustConfig(raw: unknown): ManagedTrustConfig | null {
  if (!raw || typeof raw !== 'object') {
    return null;
  }
  const obj = raw as Record<string, unknown>;
  if (obj.schemaVersion !== 1 || obj.managed !== true) {
    return null;
  }
  const keyId = typeof obj.keyId === 'string' ? obj.keyId.trim().toLowerCase() : '';
  const publicKey = typeof obj.publicKey === 'string' ? obj.publicKey.trim() : '';
  if (!keyId || !publicKey) {
    return null;
  }
  const startupPolicy = parsePolicySnapshot(obj.startupPolicy);
  if (!startupPolicy) {
    return null;
  }
  return {
    schemaVersion: 1,
    managed: true,
    killSwitch: obj.killSwitch === true,
    keyId,
    publicKey,
    nativeHostExpected: obj.nativeHostExpected !== false,
    startupPolicy,
  };
}

export async function loadManagedTrustConfig(browserApi: {
  storage?: { managed?: { get?: () => Promise<unknown> } };
}): Promise<ManagedTrustConfig | null> {
  const getFn = browserApi.storage?.managed?.get;
  if (typeof getFn !== 'function') {
    return null;
  }
  try {
    const raw = await getFn.call(browserApi.storage?.managed);
    return parseManagedTrustConfig(raw);
  } catch {
    // Missing managed storage manifest on legacy/unmanaged installs.
    return null;
  }
}
