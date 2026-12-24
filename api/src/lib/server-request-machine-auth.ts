import type { Request, Response } from 'express';

import * as classroomStorage from './classroom-storage.js';
import { hashMachineToken } from './machine-download-token.js';
import { isMachineRequestTokenFor, readMachineRequestTokenId } from './machine-request-token.js';
import { getBearerTokenValue } from './server-request-http.js';

type MachineByToken = Awaited<ReturnType<typeof classroomStorage.getMachineByDownloadTokenHash>>;
export type AuthenticatedMachine = NonNullable<MachineByToken>;
type MachineHostnameRecord = Pick<AuthenticatedMachine, 'hostname' | 'reportedHostname'>;

export function validateMachineHostnameAccess(
  machine: MachineHostnameRecord,
  hostname: string
): { ok: true; requestedHostname: string } | { ok: false; requestedHostname: string } {
  const requestedHostname = hostname.trim().toLowerCase();
  if (!requestedHostname) {
    return { ok: false, requestedHostname };
  }

  return classroomStorage.machineHostnameMatches(machine, requestedHostname)
    ? { ok: true, requestedHostname }
    : { ok: false, requestedHostname };
}

export async function resolveMachineTokenAccess(
  machineToken: string
): Promise<AuthenticatedMachine | null> {
  const normalizedToken = machineToken.trim();
  if (!normalizedToken) {
    return null;
  }

  const tokenHash = hashMachineToken(normalizedToken);
  const machine = await classroomStorage.getMachineByDownloadTokenHash(tokenHash);
  return machine ?? null;
}

/**
 * For the request endpoints only: accepts the machine token or the request
 * token. Every other route must keep using resolveMachineTokenAccess.
 */
export async function resolveMachineRequestTokenAccess(
  token: string
): Promise<AuthenticatedMachine | null> {
  const byMachineToken = await resolveMachineTokenAccess(token);
  if (byMachineToken) {
    return byMachineToken;
  }

  const normalizedToken = token.trim();
  const machineId = readMachineRequestTokenId(normalizedToken);
  if (!machineId) {
    return null;
  }

  const machine = await classroomStorage.getMachineById(machineId);
  return machine && isMachineRequestTokenFor(normalizedToken, machine) ? machine : null;
}

/** Request endpoints only: the hostname must belong to the token's machine. */
export async function resolveMachineRequestTokenHostnameAccess(params: {
  machineToken: string;
  hostname: string;
}): Promise<
  | { ok: true; machine: AuthenticatedMachine; requestedHostname: string }
  | {
      ok: false;
      error: 'invalid-token' | 'hostname-mismatch';
      requestedHostname: string;
      machine?: AuthenticatedMachine;
    }
> {
  const requestedHostname = params.hostname.trim().toLowerCase();
  const machine = await resolveMachineRequestTokenAccess(params.machineToken);
  if (!machine) {
    return { ok: false, error: 'invalid-token', requestedHostname };
  }

  const hostnameAccess = validateMachineHostnameAccess(machine, requestedHostname);
  if (!hostnameAccess.ok) {
    return { ok: false, error: 'hostname-mismatch', requestedHostname, machine };
  }

  return {
    ok: true,
    machine,
    requestedHostname: hostnameAccess.requestedHostname,
  };
}

async function authenticateBearerMachine(
  req: Request,
  res: Response,
  resolveAccess: (token: string) => Promise<AuthenticatedMachine | null>
): Promise<AuthenticatedMachine | null> {
  const machineToken = getBearerTokenValue(req.headers.authorization);
  if (!machineToken) {
    res.status(401).json({ success: false, error: 'Authorization header required' });
    return null;
  }

  const machine = await resolveAccess(machineToken);
  if (!machine) {
    res.status(403).json({ success: false, error: 'Invalid machine token' });
    return null;
  }

  return machine;
}

export async function authenticateMachineToken(
  req: Request,
  res: Response
): Promise<AuthenticatedMachine | null> {
  return authenticateBearerMachine(req, res, resolveMachineTokenAccess);
}

/** Request endpoints only; see resolveMachineRequestTokenAccess. */
export async function authenticateMachineRequestToken(
  req: Request,
  res: Response
): Promise<AuthenticatedMachine | null> {
  return authenticateBearerMachine(req, res, resolveMachineRequestTokenAccess);
}
