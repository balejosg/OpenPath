/**
 * Request token: lets an endpoint file unblock and application requests, and
 * nothing else. It is derived, never stored:
 *
 *   ort1.<base64url(machine id)>.<base64url(HMAC-SHA256(key, id \0 download token hash))>
 *
 * The key is separated from JWT_SECRET by a label. Because the HMAC covers the
 * current download token hash, replacing the machine token retires it.
 */

import { createHmac, timingSafeEqual } from 'node:crypto';

import { JWT_SECRET } from './auth-config.js';

const VERSION = 'ort1';
const KEY_LABEL = 'openpath:machine-request-token:v1';
const MACHINE_ID_PATTERN = /^[\x21-\x7e]{1,50}$/;

export interface MachineRequestTokenSubject {
  id: string;
  downloadTokenHash: string | null;
}

export function createMachineRequestToken(machine: MachineRequestTokenSubject): string | null {
  if (!machine.downloadTokenHash) {
    return null;
  }

  const key = createHmac('sha256', JWT_SECRET).update(KEY_LABEL).digest();
  const mac = createHmac('sha256', key)
    .update(`${machine.id}\0${machine.downloadTokenHash}`)
    .digest('base64url');

  return `${VERSION}.${Buffer.from(machine.id).toString('base64url')}.${mac}`;
}

/** The machine id a request token claims; proves nothing until verified. */
export function readMachineRequestTokenId(token: string): string | null {
  const [version, encodedId, mac, ...rest] = token.split('.');
  if (version !== VERSION || !encodedId || !mac || rest.length > 0) {
    return null;
  }

  const machineId = Buffer.from(encodedId, 'base64url').toString('utf8');
  const isCanonical = Buffer.from(machineId).toString('base64url') === encodedId;

  return isCanonical && MACHINE_ID_PATTERN.test(machineId) ? machineId : null;
}

export function isMachineRequestTokenFor(
  token: string,
  machine: MachineRequestTokenSubject
): boolean {
  const expected = createMachineRequestToken(machine);
  if (expected === null) {
    return false;
  }

  const provided = Buffer.from(token);
  const issued = Buffer.from(expected);

  return provided.length === issued.length && timingSafeEqual(provided, issued);
}
