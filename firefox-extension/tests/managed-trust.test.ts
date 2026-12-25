import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import { loadManagedTrustConfig, parseManagedTrustConfig } from '../src/lib/managed-trust.js';

void describe('managed-trust', () => {
  void it('parses a valid managed 3rdparty config', () => {
    const parsed = parseManagedTrustConfig({
      schemaVersion: 1,
      managed: true,
      killSwitch: false,
      keyId: '0123456789ABCDEF',
      publicKey:
        'BCrgTeYZs6ynSx7wPZOjhF8TOFkiqQNOMSDuaJQNFo1NGShdV_ihM4Pe98D1FLuOgYG4WUxRzOa8mKcvm6c9NLs',
      nativeHostExpected: true,
      startupPolicy: {
        policyVersion: 'v1',
        policyActive: true,
        disabled: false,
        failOpen: false,
        captivePortalActive: false,
        embeddedOnlyGuardDisabled: false,
        blockedPaths: ['example.edu/games*'],
        allowedPaths: [],
        blockedSubdomains: ['ads.example.edu'],
        loopbackDecision: 'blocked',
        localContentDecision: 'blocked',
        embeddedOnlyDomains: ['cdn.example.net'],
        captivePortalDomains: ['Portal.Example.EDU.'],
      },
    });
    assert.ok(parsed);
    assert.equal(parsed.keyId, '0123456789abcdef');
    assert.deepEqual(parsed.startupPolicy.captivePortalDomains, ['portal.example.edu']);
  });

  void it('returns null on missing, unmanaged, or throwing storage.managed', async () => {
    assert.equal(parseManagedTrustConfig({ schemaVersion: 1, managed: false }), null);
    assert.equal(
      await loadManagedTrustConfig({
        storage: {
          managed: {
            get: () => Promise.reject(new Error('Managed storage manifest not found')),
          },
        },
      }),
      null
    );
    assert.equal(await loadManagedTrustConfig({}), null);
  });
});
