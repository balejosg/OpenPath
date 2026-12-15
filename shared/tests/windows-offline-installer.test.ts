import assert from 'node:assert/strict';
import { describe, it } from 'node:test';

import {
  ENROLLMENT_PIN_ALPHABET,
  ENROLLMENT_PIN_INPUT_SCHEMA,
  ENROLLMENT_PIN_LENGTH,
  formatEnrollmentPin,
  MAX_WINDOWS_OFFLINE_INSTALLER_API_URL_LENGTH,
  MAX_WINDOWS_OFFLINE_INSTALLER_APPROVED_STUDENT_BROWSERS,
  MAX_WINDOWS_OFFLINE_INSTALLER_APPROVED_STUDENT_BROWSER_LENGTH,
  MAX_WINDOWS_OFFLINE_INSTALLER_CAPTIVE_PORTAL_DOMAINS,
  MAX_WINDOWS_OFFLINE_INSTALLER_CAPTIVE_PORTAL_DOMAIN_LENGTH,
  MAX_WINDOWS_OFFLINE_INSTALLER_CLASSROOM_ID_LENGTH,
  MAX_WINDOWS_OFFLINE_INSTALLER_ENROLLMENT_TOKEN_LENGTH,
  normalizeEnrollmentPin,
  WINDOWS_OFFLINE_INSTALLER_ANY_CONFIG_SCHEMA,
  WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA,
  WINDOWS_OFFLINE_INSTALLER_EPILOGUE_SIZE,
  WINDOWS_OFFLINE_INSTALLER_HEADER_MAGIC,
  WINDOWS_OFFLINE_INSTALLER_HEADER_SIZE,
  WINDOWS_OFFLINE_INSTALLER_PAYLOAD_SCHEMA,
  WINDOWS_OFFLINE_INSTALLER_REUSABLE_CONFIG_SCHEMA,
  WINDOWS_OFFLINE_INSTALLER_REUSABLE_SCHEMA_VERSION,
  WINDOWS_OFFLINE_INSTALLER_SCHEMA_VERSION,
  WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH,
  WINDOWS_OFFLINE_INSTALLER_TRAILER_SIZE,
} from '../src/windows-offline-installer.js';

const validConfig = {
  schemaVersion: WINDOWS_OFFLINE_INSTALLER_SCHEMA_VERSION,
  apiUrl: 'https://example.invalid/api',
  classroomId: 'classroom-123',
  enrollmentToken: 'header.payload.signature',
  enrollmentTokenExpiresAt: '2026-08-22T10:00:00.000Z',
  captivePortalDomains: ['login.example.invalid'],
  options: {
    approvedStudentBrowsers: ['Firefox'],
    installFirefoxIfMissing: true,
    enforceManagedBrowserBoundary: true,
    appControlProfile: 'StrictApplicationAllowlist',
    approvedApplicationCatalog: { schemaVersion: 1, applications: [] },
  },
} as const;

void describe('windows offline installer contract', () => {
  void it('parses a valid config payload', () => {
    assert.deepEqual(WINDOWS_OFFLINE_INSTALLER_PAYLOAD_SCHEMA.parse(validConfig), validConfig);
    assert.deepEqual(WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse(validConfig), validConfig);
  });

  void it('rejects a non-https apiUrl and an oversized apiUrl', () => {
    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        apiUrl: 'http://example.invalid/api',
      })
    );

    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        apiUrl: `https://example.invalid/${'a'.repeat(MAX_WINDOWS_OFFLINE_INSTALLER_API_URL_LENGTH)}`,
      })
    );
  });

  void it('rejects oversized classroom ids and enrollment tokens', () => {
    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        classroomId: 'c'.repeat(MAX_WINDOWS_OFFLINE_INSTALLER_CLASSROOM_ID_LENGTH + 1),
      })
    );

    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        enrollmentToken: 't'.repeat(MAX_WINDOWS_OFFLINE_INSTALLER_ENROLLMENT_TOKEN_LENGTH + 1),
      })
    );
  });

  void it('rejects non-utc and invalid enrollment token expiry timestamps', () => {
    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        enrollmentTokenExpiresAt: '2026-08-22T10:00:00.000+02:00',
      })
    );

    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        enrollmentTokenExpiresAt: '2026-02-30T10:00:00.000Z',
      })
    );
  });

  void it('rejects oversized arrays and oversized array members', () => {
    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        captivePortalDomains: Array.from(
          { length: MAX_WINDOWS_OFFLINE_INSTALLER_CAPTIVE_PORTAL_DOMAINS + 1 },
          (_, index) => `portal-${index}.example.invalid`
        ),
      })
    );

    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        captivePortalDomains: [
          `${'a'.repeat(MAX_WINDOWS_OFFLINE_INSTALLER_CAPTIVE_PORTAL_DOMAIN_LENGTH - 8)}.invalid`,
        ],
      })
    );

    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        options: {
          ...validConfig.options,
          approvedStudentBrowsers: Array.from(
            { length: MAX_WINDOWS_OFFLINE_INSTALLER_APPROVED_STUDENT_BROWSERS + 1 },
            (_, index) => `Browser-${index}`
          ),
        },
      })
    );

    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        options: {
          ...validConfig.options,
          approvedStudentBrowsers: [
            'B'.repeat(MAX_WINDOWS_OFFLINE_INSTALLER_APPROVED_STUDENT_BROWSER_LENGTH + 1),
          ],
        },
      })
    );
  });

  void it('rejects unknown keys at the root and options levels', () => {
    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        extra: true,
      })
    );

    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_CONFIG_SCHEMA.parse({
        ...validConfig,
        options: {
          ...validConfig.options,
          extra: true,
        },
      })
    );
  });

  void it('parses a reusable schemaVersion 2 config without classroom or token fields', () => {
    const reusable = {
      schemaVersion: WINDOWS_OFFLINE_INSTALLER_REUSABLE_SCHEMA_VERSION,
      apiUrl: 'https://example.invalid/api',
      options: validConfig.options,
    } as const;

    assert.deepEqual(WINDOWS_OFFLINE_INSTALLER_REUSABLE_CONFIG_SCHEMA.parse(reusable), reusable);
    assert.deepEqual(WINDOWS_OFFLINE_INSTALLER_ANY_CONFIG_SCHEMA.parse(reusable), reusable);
    assert.deepEqual(WINDOWS_OFFLINE_INSTALLER_ANY_CONFIG_SCHEMA.parse(validConfig), validConfig);
    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_REUSABLE_CONFIG_SCHEMA.parse({
        ...reusable,
        classroomId: 'classroom-123',
      })
    );
    assert.throws(() =>
      WINDOWS_OFFLINE_INSTALLER_REUSABLE_CONFIG_SCHEMA.parse({
        ...reusable,
        enrollmentToken: 'token',
      })
    );
  });

  void it('exports the enrollment PIN alphabet, normalization, formatting, and input schema', () => {
    assert.equal(ENROLLMENT_PIN_ALPHABET, '23456789ABCDEFGHJKMNPQRSTVWXYZ');
    assert.equal(ENROLLMENT_PIN_ALPHABET.length, 30);
    assert.equal(ENROLLMENT_PIN_LENGTH, 8);
    assert.equal(normalizeEnrollmentPin(' a7k9-3m2p '), 'A7K93M2P');
    assert.equal(normalizeEnrollmentPin('A7K9 3M2P'), 'A7K93M2P');
    assert.equal(formatEnrollmentPin('a7k93m2p'), 'A7K9-3M2P');
    assert.equal(ENROLLMENT_PIN_INPUT_SCHEMA.parse(' a7k9-3m2p '), 'A7K93M2P');
    assert.throws(() => normalizeEnrollmentPin('A7K9-3M20'));
    assert.throws(() => normalizeEnrollmentPin('A7K9-3M2I'));
    assert.throws(() => ENROLLMENT_PIN_INPUT_SCHEMA.parse('short'));
  });

  void it('exports sane trailer constants', () => {
    assert.equal(WINDOWS_OFFLINE_INSTALLER_SCHEMA_VERSION, 1);
    assert.equal(WINDOWS_OFFLINE_INSTALLER_REUSABLE_SCHEMA_VERSION, 2);
    assert.equal(WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH, 65_536);
    assert.equal(WINDOWS_OFFLINE_INSTALLER_HEADER_MAGIC.length, 8);
    assert.equal(WINDOWS_OFFLINE_INSTALLER_HEADER_SIZE, 52);
    assert.equal(WINDOWS_OFFLINE_INSTALLER_EPILOGUE_SIZE, 16);
    assert.equal(
      WINDOWS_OFFLINE_INSTALLER_TRAILER_SIZE,
      WINDOWS_OFFLINE_INSTALLER_HEADER_SIZE +
        WINDOWS_OFFLINE_INSTALLER_SLOT_LENGTH +
        WINDOWS_OFFLINE_INSTALLER_EPILOGUE_SIZE
    );
  });
});
