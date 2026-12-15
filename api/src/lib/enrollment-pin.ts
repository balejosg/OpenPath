import {
  createCipheriv,
  createDecipheriv,
  createHmac,
  hkdfSync,
  randomBytes,
  randomInt,
} from 'node:crypto';

import {
  ENROLLMENT_PIN_ALPHABET,
  ENROLLMENT_PIN_INPUT_SCHEMA,
  ENROLLMENT_PIN_LENGTH,
  formatEnrollmentPin,
  normalizeEnrollmentPin,
} from '@openpath/shared/windows-offline-installer';

export {
  ENROLLMENT_PIN_ALPHABET,
  ENROLLMENT_PIN_INPUT_SCHEMA,
  ENROLLMENT_PIN_LENGTH,
  formatEnrollmentPin,
  normalizeEnrollmentPin,
};

export class EnrollmentPinSecretError extends Error {
  constructor(message = 'Enrollment PIN secret is not configured') {
    super(message);
    this.name = 'EnrollmentPinSecretError';
  }
}

const HMAC_KEY_INFO = 'openpath:enrollment-pin:hmac:v1';
const ENCRYPTION_KEY_INFO = 'openpath:enrollment-pin:encryption:v1';
const KEY_SALT = 'openpath:enrollment-pin:kdf-salt:v1';
const IV_LENGTH = 12;
const AUTH_TAG_LENGTH = 16;

export function resolveEnrollmentPinSecret(
  env: Readonly<Record<string, string | undefined>> = process.env,
  fallbackSecret?: string
): string {
  const candidates = [
    env.ENROLLMENT_PIN_SECRET?.trim(),
    env.OPENPATH_ENROLLMENT_PIN_SECRET?.trim(),
    fallbackSecret?.trim(),
  ];
  const secret = candidates.find(
    (value): value is string => typeof value === 'string' && value.length > 0
  );
  if (!secret) {
    throw new EnrollmentPinSecretError();
  }
  return secret;
}

function deriveKey(secret: string, info: string): Buffer {
  const trimmed = secret.trim();
  if (trimmed.length === 0) {
    throw new EnrollmentPinSecretError();
  }

  return Buffer.from(
    hkdfSync(
      'sha256',
      Buffer.from(trimmed, 'utf8'),
      Buffer.from(KEY_SALT, 'utf8'),
      Buffer.from(info, 'utf8'),
      32
    )
  );
}

export function deriveEnrollmentPinKeys(secret: string): {
  hmacKey: Buffer;
  encryptionKey: Buffer;
} {
  return {
    hmacKey: deriveKey(secret, HMAC_KEY_INFO),
    encryptionKey: deriveKey(secret, ENCRYPTION_KEY_INFO),
  };
}

export function generateEnrollmentPin(): string {
  let pin = '';
  for (let index = 0; index < ENROLLMENT_PIN_LENGTH; index += 1) {
    pin += ENROLLMENT_PIN_ALPHABET.charAt(randomInt(ENROLLMENT_PIN_ALPHABET.length));
  }
  return pin;
}

export function hashEnrollmentPin(pin: string, secret: string): string {
  const normalized = normalizeEnrollmentPin(pin);
  const { hmacKey } = deriveEnrollmentPinKeys(secret);
  return createHmac('sha256', hmacKey).update(normalized, 'utf8').digest('hex');
}

export function encryptEnrollmentPin(pin: string, classroomId: string, secret: string): string {
  const normalized = normalizeEnrollmentPin(pin);
  if (classroomId.length === 0) {
    throw new Error('classroomId is required to encrypt an enrollment PIN');
  }

  const { encryptionKey } = deriveEnrollmentPinKeys(secret);
  const iv = randomBytes(IV_LENGTH);
  const cipher = createCipheriv('aes-256-gcm', encryptionKey, iv);
  cipher.setAAD(Buffer.from(classroomId, 'utf8'));
  const ciphertext = Buffer.concat([cipher.update(normalized, 'utf8'), cipher.final()]);
  const authTag = cipher.getAuthTag();
  return Buffer.concat([iv, authTag, ciphertext]).toString('base64url');
}

export function decryptEnrollmentPin(
  protectedPayload: string,
  classroomId: string,
  secret: string
): string {
  if (classroomId.length === 0) {
    throw new Error('classroomId is required to decrypt an enrollment PIN');
  }

  const raw = Buffer.from(protectedPayload, 'base64url');
  if (raw.length <= IV_LENGTH + AUTH_TAG_LENGTH) {
    throw new Error('Encrypted enrollment PIN is malformed');
  }

  const iv = raw.subarray(0, IV_LENGTH);
  const authTag = raw.subarray(IV_LENGTH, IV_LENGTH + AUTH_TAG_LENGTH);
  const ciphertext = raw.subarray(IV_LENGTH + AUTH_TAG_LENGTH);
  const { encryptionKey } = deriveEnrollmentPinKeys(secret);
  const decipher = createDecipheriv('aes-256-gcm', encryptionKey, iv);
  decipher.setAAD(Buffer.from(classroomId, 'utf8'));
  decipher.setAuthTag(authTag);
  const plaintext = Buffer.concat([decipher.update(ciphertext), decipher.final()]).toString('utf8');
  return normalizeEnrollmentPin(plaintext);
}
