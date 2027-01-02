import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { setConfigForTests, loadConfig } from '../src/config.js';
import {
  computeSessionCredential,
  verifySessionCredential,
} from '../src/lib/session-credential.js';

setConfigForTests(
  loadConfig({
    ...process.env,
    NODE_ENV: 'test',
    JWT_SECRET: 'session-credential-test-secret',
  })
);

void describe('session credential', () => {
  const subject = {
    id: 'user_12345678',
    passwordHash: 'hash-one',
    googleId: undefined,
  };

  void test('derives a stable truncated HMAC from id, password hash, and Google id', () => {
    const credential = computeSessionCredential(subject);

    assert.equal(typeof credential, 'string');
    assert.equal(credential.length, 32);
    assert.equal(computeSessionCredential({ ...subject, googleId: null as never }), credential);
    assert.notEqual(computeSessionCredential({ ...subject, passwordHash: 'hash-two' }), credential);
    assert.notEqual(computeSessionCredential({ ...subject, googleId: 'google-1' }), credential);
    assert.notEqual(computeSessionCredential({ ...subject, id: 'user_87654321' }), credential);
  });

  void test('compares credentials in constant time and rejects missing or different values', () => {
    const credential = computeSessionCredential(subject);

    assert.equal(verifySessionCredential({ cred: credential }, subject), true);
    assert.equal(verifySessionCredential({}, subject), false);
    assert.equal(verifySessionCredential({ cred: '' }, subject), false);
    assert.equal(verifySessionCredential({ cred: 'short' }, subject), false);
    assert.equal(
      verifySessionCredential({ cred: credential }, { ...subject, passwordHash: 'other' }),
      false
    );
  });
});
