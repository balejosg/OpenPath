import crypto from 'node:crypto';

import jwt, { type SignOptions } from 'jsonwebtoken';

import { getJwtAccessExpiry, getJwtRefreshExpiry, getJwtSecret } from './auth-config.js';
import { computeSessionCredential } from './session-credential.js';
import type { RoleInfo, SessionUser, JWTPayload } from '../types/index.js';

export interface TokensResult {
  accessToken: string;
  refreshToken: string;
  expiresIn: string;
  tokenType: 'Bearer';
}

export function generateAccessToken(user: SessionUser, roles: RoleInfo[] = []): string {
  const payload: JWTPayload = {
    sub: user.id,
    email: user.email,
    name: user.name,
    roles: roles.map((role) => ({
      role: role.role,
      groupIds: role.groupIds,
    })),
    type: 'access',
    cred: computeSessionCredential(user),
  };

  return jwt.sign(payload, getJwtSecret(), {
    expiresIn: getJwtAccessExpiry(),
    issuer: 'openpath-api',
    jwtid: crypto.randomUUID(),
  } as SignOptions);
}

export function generateRefreshToken(user: SessionUser): string {
  return jwt.sign(
    {
      sub: user.id,
      type: 'refresh',
      cred: computeSessionCredential(user),
    },
    getJwtSecret(),
    {
      expiresIn: getJwtRefreshExpiry(),
      issuer: 'openpath-api',
      jwtid: crypto.randomUUID(),
    } as SignOptions
  );
}

export function generateTokens(user: SessionUser, roles: RoleInfo[] = []): TokensResult {
  return {
    accessToken: generateAccessToken(user, roles),
    refreshToken: generateRefreshToken(user),
    expiresIn: getJwtAccessExpiry(),
    tokenType: 'Bearer',
  };
}
