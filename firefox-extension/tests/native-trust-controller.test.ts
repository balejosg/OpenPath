import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { NATIVE_HOST_TAMPERED_REASON } from '../src/lib/blocked-screen-contract.js';
import type { PolicySnapshot } from '../src/lib/managed-trust.js';
import { createNativeTrustController } from '../src/lib/native-trust-controller.js';

function b64u(bytes: Uint8Array): string {
  return Buffer.from(bytes)
    .toString('base64')
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/g, '');
}

async function createTrustFixture(options?: {
  nativeHostExpected?: boolean;
  killSwitch?: boolean;
}): Promise<{
  keyId: string;
  managed: {
    schemaVersion: 1;
    managed: true;
    killSwitch: boolean;
    keyId: string;
    publicKey: string;
    nativeHostExpected: boolean;
    startupPolicy: PolicySnapshot;
  };
  startupPolicy: PolicySnapshot;
  sign: (payload: Record<string, unknown>) => Promise<{
    schemaVersion: 1;
    alg: 'ES256';
    keyId: string;
    payloadB64Url: string;
    signatureB64Url: string;
  }>;
}> {
  const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, [
    'sign',
    'verify',
  ]);
  const rawPub = new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey));
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', rawPub));
  const keyId = Buffer.from(digest.slice(0, 8)).toString('hex');
  const startupPolicy: PolicySnapshot = {
    policyVersion: 'startup-v1',
    policyActive: true,
    disabled: false,
    failOpen: false,
    captivePortalActive: false,
    embeddedOnlyGuardDisabled: false,
    blockedPaths: ['example.edu/games*'],
    allowedPaths: [],
    blockedSubdomains: [],
    loopbackDecision: 'blocked',
    localContentDecision: 'blocked',
    embeddedOnlyDomains: [],
    captivePortalDomains: ['portal.example.edu'],
  };
  const managed = {
    schemaVersion: 1 as const,
    managed: true as const,
    killSwitch: options?.killSwitch ?? false,
    keyId,
    publicKey: b64u(rawPub),
    nativeHostExpected: options?.nativeHostExpected ?? true,
    startupPolicy,
  };
  const sign = async (
    payload: Record<string, unknown>
  ): Promise<{
    schemaVersion: 1;
    alg: 'ES256';
    keyId: string;
    payloadB64Url: string;
    signatureB64Url: string;
  }> => {
    const payloadB64Url = b64u(new TextEncoder().encode(JSON.stringify(payload)));
    const sig = new Uint8Array(
      await crypto.subtle.sign(
        { name: 'ECDSA', hash: 'SHA-256' },
        pair.privateKey,
        new TextEncoder().encode(payloadB64Url)
      )
    );
    return {
      schemaVersion: 1 as const,
      alg: 'ES256' as const,
      keyId,
      payloadB64Url,
      signatureB64Url: b64u(sig),
    };
  };
  return { keyId, managed, startupPolicy, sign };
}

void describe('native-trust-controller', () => {
  void it('stays unmanaged when killSwitch is enabled', async () => {
    const fx = await createTrustFixture({ killSwitch: true });
    const controller = createNativeTrustController({
      browserApi: { storage: { managed: { get: () => Promise.resolve(fx.managed) } } },
      extensionOrigin: 'moz-extension://ext-id/',
      getSignedPolicy: () => Promise.resolve({ success: false }),
    });
    assert.equal(await controller.init(), 'unmanaged');
    assert.equal(controller.isManaged(), false);
  });

  void it('keeps startup baseline on 60a missing host and warns only when expected', async () => {
    const fx = await createTrustFixture({ nativeHostExpected: true });
    const applied: PolicySnapshot[] = [];
    const reasons: (string | null)[] = [];
    const controller = createNativeTrustController({
      browserApi: { storage: { managed: { get: () => Promise.resolve(fx.managed) } } },
      extensionOrigin: 'moz-extension://ext-id/',
      getSignedPolicy: () => Promise.reject(new Error('port closed')),
      getLastPortError: () => 'Error: No such native application whitelist_native_host',
      onSnapshotApplied: (snapshot) => applied.push(snapshot),
      onStateChange: (_state, reason) => reasons.push(reason),
    });
    assert.equal(await controller.init(), 'degraded-startup');
    assert.equal(applied.length, 1);
    assert.equal(applied[0]?.policyVersion, 'startup-v1');
    assert.equal(
      controller.evaluateRequest({ type: 'main_frame', url: 'https://example.edu/' }),
      null
    );
    assert.ok(reasons.some((r) => r?.includes('No such native application')));

    const fxNoHost = await createTrustFixture({ nativeHostExpected: false });
    const noHostReasons: (string | null)[] = [];
    const noHostCtrl = createNativeTrustController({
      browserApi: { storage: { managed: { get: () => Promise.resolve(fxNoHost.managed) } } },
      extensionOrigin: 'moz-extension://ext-id/',
      getSignedPolicy: () =>
        Promise.resolve({ success: false, error: 'signed-policy-unavailable' }),
      onStateChange: (_state, reason) => noHostReasons.push(reason),
    });
    assert.equal(await noHostCtrl.init(), 'degraded-startup');
    assert.equal(noHostCtrl.getTamperReason(), null);
    assert.ok(noHostReasons.every((r) => r === null));
  });

  void it('enters strict tamper block on invalid signature (60b) while keeping portal hosts open', async () => {
    const fx = await createTrustFixture();
    const nowMs = Date.parse('2026-12-25T12:00:00Z');
    const valid = await fx.sign({
      ...fx.startupPolicy,
      schemaVersion: 1,
      seq: 1,
      issuedAt: '2026-12-25T11:59:00Z',
      expiresAt: '2026-12-25T12:05:00Z',
      policyVersion: 'live-v2',
    });
    let response = { success: true, envelope: valid };
    const controller = createNativeTrustController({
      browserApi: { storage: { managed: { get: () => Promise.resolve(fx.managed) } } },
      extensionOrigin: 'moz-extension://ext-id/',
      getSignedPolicy: () => Promise.resolve(response),
      now: () => nowMs,
    });
    assert.equal(await controller.init(), 'verified');
    assert.equal(controller.getActiveSnapshot()?.policyVersion, 'live-v2');

    // Spoofed host flips payload without a valid signature
    response = {
      success: true,
      envelope: { ...valid, payloadB64Url: `${valid.payloadB64Url}A` },
    };
    assert.equal(await controller.refresh(), 'tampered');
    const blocked = controller.evaluateRequest({ type: 'main_frame', url: 'https://example.edu/' });
    assert.equal(blocked?.reason, NATIVE_HOST_TAMPERED_REASON);
    assert.ok(blocked.redirectUrl?.includes(NATIVE_HOST_TAMPERED_REASON));
    assert.equal(
      controller.evaluateRequest({ type: 'main_frame', url: 'https://portal.example.edu/login' }),
      null
    );
    assert.equal(
      controller.evaluateRequest({
        type: 'main_frame',
        url: 'moz-extension://ext-id/blocked/blocked.html',
      }),
      null
    );
  });

  void it('enters tampered mode when a live host returns a non-protocol JSON object', async () => {
    const fx = await createTrustFixture();
    const controller = createNativeTrustController({
      browserApi: { storage: { managed: { get: () => Promise.resolve(fx.managed) } } },
      extensionOrigin: 'moz-extension://ext-id/',
      getSignedPolicy: () => Promise.resolve({ hello: 'spoof' } as never),
    });
    assert.equal(await controller.init(), 'tampered');
    assert.equal(controller.getTamperReason(), 'invalid-shape');
  });
});
