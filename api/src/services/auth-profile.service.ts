import * as auth from '../lib/auth.js';
import * as resetTokenStorage from '../lib/reset-token-storage.js';
import * as roleStorage from '../lib/role-storage.js';
import * as userStorage from '../lib/user-storage.js';
import { logger } from '../lib/logger.js';
import { withTransaction } from '../db/index.js';
import type { AuthUser } from '../types/index.js';
import { getErrorMessage } from '@openpath/shared';
import {
  buildAuthUser,
  buildLoginResponse,
  type AuthResult,
  type ChangePasswordResponse,
  mapRoleInfo,
} from './auth-shared.js';

export async function getProfile(userId: string): Promise<AuthResult<{ user: AuthUser }>> {
  const user = await userStorage.getUserById(userId);
  if (!user) {
    return { ok: false, error: { code: 'NOT_FOUND', message: 'User not found' } };
  }

  const roleInfo = mapRoleInfo(await roleStorage.getUserRoles(user.id));
  return { ok: true, data: { user: buildAuthUser(user, roleInfo) } };
}

export async function changePassword(
  userId: string,
  currentPassword: string,
  newPassword: string
): Promise<AuthResult<ChangePasswordResponse>> {
  try {
    if (!currentPassword || !newPassword) {
      return {
        ok: false,
        error: { code: 'BAD_REQUEST', message: 'Current and new password are required' },
      };
    }

    if (newPassword.length < 8) {
      return {
        ok: false,
        error: { code: 'BAD_REQUEST', message: 'New password must be at least 8 characters' },
      };
    }

    const user = await userStorage.getUserById(userId);
    if (!user) {
      return { ok: false, error: { code: 'NOT_FOUND', message: 'User not found' } };
    }

    if (!user.passwordHash) {
      return {
        ok: false,
        error: {
          code: 'BAD_REQUEST',
          message: 'This account has no password set. Use password recovery to set one.',
        },
      };
    }

    const expectedPasswordHash = user.passwordHash;
    const isValidCurrentPassword = await userStorage.verifyPassword(user, currentPassword);
    if (!isValidCurrentPassword) {
      return {
        ok: false,
        error: { code: 'BAD_REQUEST', message: 'Current password is incorrect' },
      };
    }

    const newPasswordHash = await userStorage.hashPassword(newPassword);
    const updatedUser = await withTransaction(async (tx) => {
      const locked = await userStorage.getUserByIdForUpdate(user.id, tx);
      if (!locked) {
        return null;
      }

      const updated = await userStorage.updatePasswordIfHashMatches(
        user.id,
        expectedPasswordHash,
        newPasswordHash,
        tx
      );
      if (!updated) {
        return null;
      }

      await resetTokenStorage.deleteUserTokens(user.id, tx);
      return updated;
    });
    if (!updatedUser) {
      return {
        ok: false,
        error: {
          code: 'UNAUTHORIZED',
          message: 'The account changed while updating the password. Please sign in again.',
        },
      };
    }

    const roleInfo = mapRoleInfo(await roleStorage.getUserRoles(updatedUser.id));
    const tokens = auth.generateTokens(updatedUser, roleInfo);
    const session = buildLoginResponse(tokens, updatedUser, roleInfo);

    return { ok: true, data: { success: true, ...session } };
  } catch (error) {
    logger.error('auth.changePassword error', { error: getErrorMessage(error) });
    return {
      ok: false,
      error: { code: 'UNAUTHORIZED', message: getErrorMessage(error) },
    };
  }
}

export const AuthProfileService = {
  getProfile,
  changePassword,
};

export default AuthProfileService;
