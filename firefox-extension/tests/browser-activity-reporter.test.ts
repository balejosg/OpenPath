import test from 'node:test';
import assert from 'node:assert/strict';
import { createBrowserActivityReporter } from '../src/lib/browser-activity-reporter.js';

void test('browser activity reporter skips when host is not capable and sends once capable', async () => {
  let capable = false;
  let now = 1_000;
  let sent = 0;

  const reporter = createBrowserActivityReporter({
    isCapable: () => capable,
    intervalMs: 60_000,
    now: () => now,
    send: () => {
      sent += 1;
      return Promise.resolve({ success: true });
    },
  });

  reporter.noteActivity();
  assert.equal(sent, 0);

  capable = true;
  reporter.noteActivity();
  await Promise.resolve();
  assert.equal(sent, 1);

  // Throttled within intervalMs
  now += 30_000;
  reporter.noteActivity();
  await Promise.resolve();
  assert.equal(sent, 1);

  // Allowed once intervalMs has elapsed
  now += 30_000;
  reporter.noteActivity();
  await Promise.resolve();
  assert.equal(sent, 2);
});

void test('browser activity reporter suppresses concurrent in-flight pulses and reports errors', async () => {
  let now = 1_000;
  let sent = 0;
  let errors = 0;
  let rejectSend: ((reason?: unknown) => void) | undefined;

  const reporter = createBrowserActivityReporter({
    isCapable: () => true,
    intervalMs: 1_000,
    now: () => now,
    onError: () => {
      errors += 1;
    },
    send: () => {
      sent += 1;
      return new Promise((_resolve, reject) => {
        rejectSend = reject;
      });
    },
  });

  reporter.noteActivity();
  now += 5_000;
  reporter.noteActivity();
  assert.equal(sent, 1);

  rejectSend?.(new Error('host busy'));
  await new Promise((resolve) => setTimeout(resolve, 0));
  assert.equal(errors, 1);

  now += 2_000;
  reporter.noteActivity();
  assert.equal(sent, 2);
});
