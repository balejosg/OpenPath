import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import {
  importPolicyPublicKey,
  verifySignedPolicyEnvelope,
} from '../src/lib/policy-envelope-verifier.js';

function b64u(bytes: Uint8Array): string {
  return Buffer.from(bytes)
    .toString('base64')
    .replace(/\+/g, '-')
    .replace(/\//g, '_')
    .replace(/=+$/g, '');
}

async function makeKeyAndSign(
  payload: Record<string, unknown>
): Promise<{ keyId: string; pubRawB64Url: string; envelope: Record<string, unknown> }> {
  const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, true, [
    'sign',
    'verify',
  ]);
  const rawPub = new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey));
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', rawPub));
  const keyId = Buffer.from(digest.slice(0, 8)).toString('hex');
  const payloadB64Url = b64u(new TextEncoder().encode(JSON.stringify(payload)));
  const sig = new Uint8Array(
    await crypto.subtle.sign(
      { name: 'ECDSA', hash: 'SHA-256' },
      pair.privateKey,
      new TextEncoder().encode(payloadB64Url)
    )
  );
  return {
    keyId,
    pubRawB64Url: b64u(rawPub),
    envelope: {
      schemaVersion: 1,
      alg: 'ES256',
      keyId,
      payloadB64Url,
      signatureB64Url: b64u(sig),
    },
  };
}

void describe('policy-envelope-verifier', () => {
  void it('verifies a valid ES256 envelope and rejects tampering, rollback, mismatch, and expiry', async () => {
    const nowMs = Date.parse('2026-12-25T12:00:00Z');
    const basePayload = {
      schemaVersion: 1,
      seq: 5,
      issuedAt: '2026-12-25T11:59:00Z',
      expiresAt: '2026-12-25T12:04:00Z',
      policyVersion: 'v5',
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
      captivePortalDomains: [],
    };
    const { keyId, pubRawB64Url, envelope } = await makeKeyAndSign(basePayload);
    const cryptoKey = await importPolicyPublicKey(pubRawB64Url);
    assert.ok(cryptoKey);

    const okRes = await verifySignedPolicyEnvelope({
      envelope,
      cryptoKey,
      expectedKeyId: keyId,
      minSeq: 5,
      nowMs,
    });
    assert.equal(okRes.ok, true);

    const tampered = { ...envelope, payloadB64Url: `${String(envelope.payloadB64Url)}A` };
    assert.deepEqual(
      await verifySignedPolicyEnvelope({
        envelope: tampered,
        cryptoKey,
        expectedKeyId: keyId,
        minSeq: 0,
        nowMs,
      }),
      { ok: false, reason: 'invalid-signature' }
    );

    assert.deepEqual(
      await verifySignedPolicyEnvelope({
        envelope,
        cryptoKey,
        expectedKeyId: '0000000000000000',
        minSeq: 0,
        nowMs,
      }),
      { ok: false, reason: 'key-mismatch' }
    );

    assert.deepEqual(
      await verifySignedPolicyEnvelope({
        envelope,
        cryptoKey,
        expectedKeyId: keyId,
        minSeq: 6,
        nowMs,
      }),
      { ok: false, reason: 'seq-rollback' }
    );

    assert.deepEqual(
      await verifySignedPolicyEnvelope({
        envelope,
        cryptoKey,
        expectedKeyId: keyId,
        minSeq: 0,
        nowMs: Date.parse('2026-12-25T12:05:00Z'),
      }),
      { ok: false, reason: 'expired' }
    );
  });
});
