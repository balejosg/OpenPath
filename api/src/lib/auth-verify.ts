import jwt from 'jsonwebtoken';

import { getJwtSecret } from './auth-config.js';
import { verifySessionCredential } from './session-credential.js';
import { getTokenStore, isBlacklisted as isTokenBlacklisted } from './token-store.js';
import { getUserById } from './user-storage-query.js';
import type { DbExecutor } from '../db/index.js';
import type { JWTPayload, RoleInfo } from '../types/index.js';
import { normalizeUserRoleString } from '@openpath/shared/roles';

const tokenStore = getTokenStore();

function normalizeDecodedRoles(decodedRaw: Record<string, unknown>): RoleInfo[] {
  const rawRoles = decodedRaw.roles;
  const normalized: RoleInfo[] = [];

  if (!Array.isArray(rawRoles)) {
    return normalized;
  }

  for (const raw of rawRoles) {
    if (raw === null || typeof raw !== 'object') continue;
    const rawRole = (raw as { role?: unknown }).role;
    const role = normalizeUserRoleString(rawRole);
    if (!role) continue;

    const rawGroupIds = (raw as { groupIds?: unknown }).groupIds;
    const groupIds = Array.isArray(rawGroupIds)
      ? rawGroupIds.filter((groupId): groupId is string => typeof groupId === 'string')
      : [];

    normalized.push({ role, groupIds });
  }

  return normalized;
}

export async function verifyToken(
  token: string,
  executor?: DbExecutor
): Promise<JWTPayload | null> {
  try {
    if (await isTokenBlacklisted(token, executor)) {
      return null;
    }

    const decodedRaw: unknown = jwt.verify(token, getJwtSecret(), {
      issuer: 'openpath-api',
    });

    if (decodedRaw === null || typeof decodedRaw !== 'object') {
      return null;
    }

    const decoded = decodedRaw as JWTPayload;
    if (typeof decoded.sub !== 'string' || decoded.sub.length === 0) {
      return null;
    }

    if (typeof decoded.cred !== 'string' || decoded.cred.length === 0) {
      return null;
    }

    const currentUser = await getUserById(decoded.sub, executor);
    if (!currentUser || !currentUser.isActive) {
      return null;
    }

    if (!verifySessionCredential(decoded, currentUser)) {
      return null;
    }

    if (decoded.type === 'access') {
      decoded.roles = normalizeDecodedRoles(decodedRaw as Record<string, unknown>);
    }

    return decoded;
  } catch {
    return null;
  }
}

export async function verifyAccessToken(token: string): Promise<JWTPayload | null> {
  const decoded = await verifyToken(token);
  return decoded?.type === 'access' ? decoded : null;
}

export async function verifyRefreshToken(token: string): Promise<JWTPayload | null> {
  const decoded = await verifyToken(token);
  return decoded?.type === 'refresh' ? decoded : null;
}

export async function cleanupBlacklist(): Promise<void> {
  await tokenStore.cleanup();
}

export async function isBlacklisted(token: string, executor?: DbExecutor): Promise<boolean> {
  return isTokenBlacklisted(token, executor);
}
