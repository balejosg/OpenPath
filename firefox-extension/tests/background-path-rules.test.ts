import { describe, mock, test } from 'node:test';
import assert from 'node:assert/strict';
import { createBackgroundPathRulesController } from '../src/lib/background-path-rules.js';
import {
  MAX_BLOCKED_PATH_RULES,
  type NativeBlockedPathsResponse,
} from '../src/lib/path-blocking.js';

function createController(
  getBlockedPaths: () => Promise<NativeBlockedPathsResponse>
): ReturnType<typeof createBackgroundPathRulesController> {
  return createBackgroundPathRulesController({
    extensionOrigin: 'moz-extension://unit-test/',
    getBlockedPaths,
  });
}

function isBlocked(
  controller: ReturnType<typeof createBackgroundPathRulesController>,
  url: string
): boolean {
  return controller.evaluateRequest({ type: 'main_frame', url } as never) !== null;
}

void describe('background blocked-path rules controller', () => {
  void test('blocks the paths that the native host returns', async () => {
    const controller = createController(() =>
      Promise.resolve({ success: true, paths: ['example.com/games'], hash: 'v1' })
    );

    await controller.init();

    assert.equal(isBlocked(controller, 'https://example.com/games'), true);
    assert.equal(isBlocked(controller, 'https://example.com/lessons'), false);
    const debug = controller.getDebugState();
    assert.equal(debug.version, 'v1');
    assert.equal(debug.count, 1);
    assert.deepEqual(debug.rawRules, ['example.com/games']);
    assert.ok(debug.compiledPatterns.length > 0);
  });

  void test('recompiles an unchanged version only when forced', async () => {
    let paths = ['example.com/old'];
    const controller = createController(() =>
      Promise.resolve({ success: true, paths, hash: 'same' })
    );
    await controller.refresh(true);
    paths = ['example.com/new'];

    assert.equal(await controller.refresh(), true);
    assert.deepEqual(controller.getDebugState().rawRules, ['example.com/old']);
    assert.deepEqual(await controller.forceRefresh(), { success: true });
    assert.deepEqual(controller.getDebugState().rawRules, ['example.com/new']);
  });

  void test('keeps the current rules when the native host fails', async () => {
    let next = (): Promise<NativeBlockedPathsResponse> =>
      Promise.resolve({ success: true, paths: ['example.com/games'], hash: 'v1' });
    const controller = createController(() => next());
    await controller.refresh(true);

    next = (): Promise<NativeBlockedPathsResponse> =>
      Promise.resolve({ success: false, error: 'native unavailable' });
    const result = await controller.forceRefresh();
    assert.equal(result.success, false);
    assert.ok(result.error);

    next = (): Promise<NativeBlockedPathsResponse> => Promise.reject(new Error('native crashed'));
    assert.equal(await controller.refresh(true), false);
    assert.equal(isBlocked(controller, 'https://example.com/games'), true);
  });

  void test('replaces the rules with the ones from a verified policy', async () => {
    const controller = createController(() =>
      Promise.resolve({ success: true, paths: ['example.com/games'], hash: 'v1' })
    );
    await controller.refresh(true);

    controller.applyVerifiedRules(['example.com/videos'], 'signed-2');

    assert.equal(isBlocked(controller, 'https://example.com/videos'), true);
    assert.equal(isBlocked(controller, 'https://example.com/games'), false);
    assert.equal(controller.getDebugState().version, 'signed-2');
  });

  void test('caps the number of rules from either source', async () => {
    const paths = Array.from(
      { length: MAX_BLOCKED_PATH_RULES + 1 },
      (_, index) => `example.com/p${String(index)}`
    );
    const controller = createController(() =>
      Promise.resolve({ success: true, paths, hash: 'large' })
    );

    await controller.refresh(true);
    assert.equal(controller.getDebugState().count, MAX_BLOCKED_PATH_RULES);
    controller.applyVerifiedRules(paths, 'signed-large');
    assert.equal(controller.getDebugState().count, MAX_BLOCKED_PATH_RULES);
  });

  void test('retries the first load with growing delays and then gives up', async () => {
    const delays: number[] = [];
    const timer = mock.method(globalThis, 'setTimeout', (handler: () => void, delay: number) => {
      delays.push(delay);
      queueMicrotask(handler);
      return 0;
    });
    let calls = 0;
    try {
      await createController(() => {
        calls += 1;
        return Promise.resolve({ success: false, error: 'native unavailable' });
      }).init();
    } finally {
      timer.mock.restore();
    }

    assert.equal(calls, 3);
    assert.deepEqual(delays, [2000, 4000, 8000]);
  });

  void test('keeps a single refresh loop and refreshes on every tick', () => {
    const ticks: (() => void)[] = [];
    const cleared: unknown[] = [];
    const set = mock.method(globalThis, 'setInterval', (handler: () => void) =>
      ticks.push(handler)
    );
    const clear = mock.method(globalThis, 'clearInterval', (id: unknown) => cleared.push(id));
    let calls = 0;
    try {
      const controller = createController(() => {
        calls += 1;
        return Promise.resolve({ success: true, paths: [], hash: 'v1' });
      });
      controller.startRefreshLoop();
      controller.startRefreshLoop();
      ticks[1]?.();
    } finally {
      set.mock.restore();
      clear.mock.restore();
    }

    assert.deepEqual(cleared, [1]);
    assert.equal(calls, 1);
  });
});
