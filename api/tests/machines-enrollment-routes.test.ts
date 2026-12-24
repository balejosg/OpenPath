import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { getRegisteredMachineRoutes } from './machines-route-test-helpers.js';

await describe('machine routes - enrollment', async () => {
  await test('registers enrollment and no download-token rotation endpoint', async () => {
    const routes = await getRegisteredMachineRoutes();

    assert.ok(routes.includes('POST /api/machines/register'));
    assert.deepEqual(
      routes.filter((route) => route.includes('rotate')),
      []
    );
  });
});
