import assert from 'node:assert';
import { after, describe, test } from 'node:test';

import type { JWTPayload } from '../src/types/index.js';
import { closeConnection, db, roles, users } from '../src/db/index.js';
import { resetDb } from './test-utils.js';

const AuthContextService = await import('../src/services/auth-context.service.js');

void describe('auth-context.service', () => {
  after(async () => {
    await closeConnection();
  });

  void test('auth context service preserves the JWT payload shape', async () => {
    await resetDb();
    const user: JWTPayload = {
      sub: 'test-user',
      email: 'teacher@example.com',
      name: 'Teacher',
      roles: [{ role: 'teacher', groupIds: ['group-1'] }],
      type: 'access',
    };

    const result = await AuthContextService.syncJwtRolesFromDb(user);
    assert.strictEqual(result.sub, user.sub);
    assert.strictEqual(result.email, user.email);
    assert.strictEqual(result.name, user.name);
    assert.ok(Array.isArray(result.roles));
    assert.strictEqual(result.type, 'access');
  });

  void test('auth context service clears JWT roles when user only has an expired DB role', async () => {
    await resetDb();
    await db.insert(users).values({
      id: 'expired-user',
      email: 'expired@example.com',
      name: 'Expired',
      passwordHash: 'hash',
      isActive: true,
      emailVerified: true,
    });
    await db.insert(roles).values({
      id: 'role_exp_1',
      userId: 'expired-user',
      role: 'admin',
      groupIds: [],
      expiresAt: new Date(Date.now() - 60_000),
    });

    const user: JWTPayload = {
      sub: 'expired-user',
      email: 'expired@example.com',
      name: 'Expired',
      roles: [{ role: 'admin', groupIds: [] }],
      type: 'access',
    };

    const result = await AuthContextService.syncJwtRolesFromDb(user);
    assert.deepStrictEqual(result.roles, []);
  });

  void test('auth context service fails closed to empty roles on DB error', async () => {
    const originalSelect = db.select.bind(db);
    (db as unknown as { select: () => never }).select = (): never => {
      throw new Error('Simulated DB failure');
    };

    try {
      const user: JWTPayload = {
        sub: 'db-err-user',
        email: 'err@example.com',
        name: 'Err',
        roles: [{ role: 'admin', groupIds: [] }],
        type: 'access',
      };

      const result = await AuthContextService.syncJwtRolesFromDb(user);
      assert.deepStrictEqual(result.roles, []);
    } finally {
      (db as unknown as { select: typeof originalSelect }).select = originalSelect;
    }
  });
});
