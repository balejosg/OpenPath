import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  ENROLLMENT_PIN_ALPHABET,
  ENROLLMENT_PIN_LENGTH,
  decryptEnrollmentPin,
  deriveEnrollmentPinKeys,
  encryptEnrollmentPin,
  formatEnrollmentPin,
  generateEnrollmentPin,
  hashEnrollmentPin,
  normalizeEnrollmentPin,
  resolveEnrollmentPinSecret,
} from '../../src/lib/enrollment-pin.js';

const SECRET = 'enrollment-pin-test-secret';

void describe('enrollment PIN cryptography', () => {
  void test('generates 8-character PINs from the exact unambiguous alphabet', () => {
    for (let index = 0; index < 200; index += 1) {
      const pin = generateEnrollmentPin();
      assert.equal(pin.length, ENROLLMENT_PIN_LENGTH);
      for (const character of pin) {
        assert.ok(ENROLLMENT_PIN_ALPHABET.includes(character));
      }
    }
  });

  void test('normalizes and formats visually grouped PIN input', () => {
    assert.equal(normalizeEnrollmentPin(' a7k9-3m2p '), 'A7K93M2P');
    assert.equal(normalizeEnrollmentPin('A7K9 3M2P'), 'A7K93M2P');
    assert.equal(formatEnrollmentPin('a7k93m2p'), 'A7K9-3M2P');
    assert.throws(() => normalizeEnrollmentPin('A7K9-3M2I'));
    assert.throws(() => normalizeEnrollmentPin('A7K9-3M20'));
    assert.throws(() => normalizeEnrollmentPin('short'));
  });

  void test('derives separate HMAC and encryption keys with HKDF and fails closed without secret', () => {
    const keys = deriveEnrollmentPinKeys(SECRET);
    assert.equal(keys.hmacKey.length, 32);
    assert.equal(keys.encryptionKey.length, 32);
    assert.equal(keys.hmacKey.equals(keys.encryptionKey), false);
    assert.throws(() => deriveEnrollmentPinKeys(''));
    assert.throws(() => resolveEnrollmentPinSecret({}));
    assert.equal(resolveEnrollmentPinSecret({ ENROLLMENT_PIN_SECRET: 'dedicated' }), 'dedicated');
    assert.equal(resolveEnrollmentPinSecret({}, 'fallback'), 'fallback');
  });

  void test('hashes deterministically and encrypts with classroom-bound AES-GCM', () => {
    const pin = 'A7K9-3M2P';
    const hash = hashEnrollmentPin(pin, SECRET);
    assert.match(hash, /^[0-9a-f]{64}$/u);
    assert.equal(hashEnrollmentPin('a7k93m2p', SECRET), hash);
    assert.notEqual(hashEnrollmentPin(pin, 'other-secret'), hash);

    const ciphertext = encryptEnrollmentPin(pin, 'classroom-1', SECRET);
    assert.equal(ciphertext.includes('A7K9'), false);
    assert.equal(ciphertext.includes('A7K93M2P'), false);
    assert.equal(decryptEnrollmentPin(ciphertext, 'classroom-1', SECRET), 'A7K93M2P');
    assert.throws(() => decryptEnrollmentPin(ciphertext, 'classroom-2', SECRET));
    assert.throws(() => decryptEnrollmentPin(ciphertext, 'classroom-1', 'wrong-secret'));
  });
});
