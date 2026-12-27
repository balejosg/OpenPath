import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';

import { normalizeAppIdentityKey } from '../src/app-identity.js';

const contractPath = resolve(
  import.meta.dirname,
  '..',
  'contracts',
  'app-control-catalog.contract.json'
);
const contract = JSON.parse(readFileSync(contractPath, 'utf8')) as {
  normalizationVectors: { input: string; key: string }[];
};

describe('normalizeAppIdentityKey', () => {
  it('normalizes every contract vector', () => {
    for (const vector of contract.normalizationVectors) {
      assert.equal(
        normalizeAppIdentityKey(vector.input),
        vector.key,
        `vector ${JSON.stringify(vector.input)}`
      );
    }
  });

  it('normalizes the core edge vectors', () => {
    assert.equal(
      normalizeAppIdentityKey('MICROSOFT® WINDOWS® OPERATING SYSTEM'),
      'MICROSOFTWINDOWSOPERATINGSYSTEM'
    );
    assert.equal(normalizeAppIdentityKey('Visual Studio Code'), 'VISUALSTUDIOCODE');
    assert.equal(normalizeAppIdentityKey('Ｇｏｏｇｌｅ Ｃｈｒｏｍｅ'), 'GOOGLECHROME');
    assert.equal(normalizeAppIdentityKey('Microsoft™ Edge'), 'MICROSOFTTMEDGE');
    assert.equal(normalizeAppIdentityKey('Straße'), 'STRAßE');
    assert.equal(normalizeAppIdentityKey('Café'), 'CAFÉ');
    assert.equal(normalizeAppIdentityKey('Cafe\u0301'), 'CAFÉ');
    assert.equal(normalizeAppIdentityKey('GitHub Copilot'), 'GITHUBCOPILOT');
  });
});
