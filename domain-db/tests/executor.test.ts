import assert from 'node:assert/strict';
import { test } from 'node:test';

import type { DbExecutor } from '../src/executor.js';

void test('DbExecutor exposes the persistence operations used by domain primitives', () => {
  const keys: Array<keyof DbExecutor> = ['select', 'insert', 'update', 'delete', 'execute'];

  assert.deepEqual([...keys].sort(), ['delete', 'execute', 'insert', 'select', 'update']);
});
