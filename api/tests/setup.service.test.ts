import { describe, it } from 'node:test';
import assert from 'node:assert/strict';

import * as setupServiceModule from '../src/services/setup.service.js';
import setupServiceDefault, { SetupService } from '../src/services/setup.service.js';
import * as setupManagement from '../src/services/setup-management.service.js';
import * as setupQuery from '../src/services/setup-query.service.js';

void describe('setup.service facade', () => {
  void it('re-exports the exact 5 named exports, SetupService, and default export', () => {
    const expectedMap: Record<string, unknown> = {
      getStatus: setupQuery.getStatus,
      createFirstAdmin: setupManagement.createFirstAdmin,
      validateToken: setupQuery.validateToken,
      getRegistrationToken: setupQuery.getRegistrationToken,
      regenerateToken: setupManagement.regenerateToken,
    };

    const expectedKeys = Object.keys(expectedMap).sort();
    assert.equal(expectedKeys.length, 5);
    assert.equal(setupServiceDefault, SetupService);
    assert.deepEqual(Object.keys(SetupService).sort(), expectedKeys);

    const namedKeys = Object.keys(setupServiceModule)
      .filter((key) => key !== 'default' && key !== 'SetupService')
      .sort();
    assert.deepEqual(namedKeys, expectedKeys);

    for (const [key, expectedFn] of Object.entries(expectedMap)) {
      assert.equal(
        (SetupService as Record<string, unknown>)[key],
        expectedFn,
        `SetupService.${key} mismatch`
      );
      assert.equal(
        (setupServiceModule as Record<string, unknown>)[key],
        expectedFn,
        `named.${key} mismatch`
      );
    }
  });

  void it('validates createFirstAdmin input before touching the database', async () => {
    const invalidEmail = await SetupService.createFirstAdmin({
      email: 'not-an-email',
      name: 'Admin',
      password: 'password123',
    });
    assert.deepEqual(invalidEmail, {
      ok: false,
      error: { code: 'INVALID_INPUT', message: 'Invalid email address', field: 'email' },
    });

    const blankName = await SetupService.createFirstAdmin({
      email: 'admin@example.com',
      name: '   ',
      password: 'password123',
    });
    assert.deepEqual(blankName, {
      ok: false,
      error: { code: 'INVALID_INPUT', message: 'Name is required', field: 'name' },
    });

    const shortPassword = await SetupService.createFirstAdmin({
      email: 'admin@example.com',
      name: 'Admin',
      password: 'short',
    });
    assert.deepEqual(shortPassword, {
      ok: false,
      error: {
        code: 'INVALID_INPUT',
        message: 'Password must be at least 8 characters',
        field: 'password',
      },
    });
  });

  void it('rejects empty or whitespace registration tokens before touching the database', async () => {
    assert.deepEqual(await SetupService.validateToken(''), { valid: false });
    assert.deepEqual(await SetupService.validateToken('   '), { valid: false });
  });
});
