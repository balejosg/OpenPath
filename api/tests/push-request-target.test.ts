import assert from 'node:assert/strict';
import { test } from 'node:test';

import { describeRequestTarget } from '../src/lib/push-command.js';

void test('push notifications name local requests instead of showing the raw rule', () => {
  assert.equal(describeRequestTarget('file://'), 'Files on the computer');
  assert.equal(describeRequestTarget('localhost'), 'Local servers (localhost)');
  assert.equal(describeRequestTarget('example.com'), 'Domain: example.com');
});
