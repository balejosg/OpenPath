import crypto from 'node:crypto';

import { getJwtSecret } from './auth-config.js';
import type { JWTPayload, SessionUser } from '../types/index.js';

const SESSION_CREDENTIAL_KEY_PREFIX = 'openpath:session-credential:v1';
const SESSION_CREDENTIAL_LENGTH = 32;

type SessionCredentialSubject = Pick<SessionUser, 'id' | 'passwordHash' | 'googleId'>;

function deriveSessionCredentialKey(): Buffer {
  return crypto.createHmac('sha256', getJwtSecret()).update(SESSION_CREDENTIAL_KEY_PREFIX).digest();
}

function serializeSessionCredentialSubject(subject: SessionCredentialSubject): string {
  return JSON.stringify([subject.id, subject.passwordHash ?? null, subject.googleId ?? null]);
}

/** The single place that derives the truncated session credential. */
export function computeSessionCredential(subject: SessionCredentialSubject): string {
  const hmac = crypto
    .createHmac('sha256', deriveSessionCredentialKey())
    .update(serializeSessionCredentialSubject(subject))
    .digest('base64url');

  return hmac.slice(0, SESSION_CREDENTIAL_LENGTH);
}

export function verifySessionCredential(
  token: Pick<JWTPayload, 'cred'>,
  subject: SessionCredentialSubject
): boolean {
  const presented = token.cred;
  if (typeof presented !== 'string' || presented.length === 0) {
    return false;
  }

  const expected = computeSessionCredential(subject);
  const presentedBytes = Buffer.from(presented, 'utf8');
  const expectedBytes = Buffer.from(expected, 'utf8');
  if (presentedBytes.length !== expectedBytes.length) {
    return false;
  }

  return crypto.timingSafeEqual(presentedBytes, expectedBytes);
}
