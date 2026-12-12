import test from 'node:test';
import assert from 'node:assert/strict';

import * as firefox from 'selenium-webdriver/firefox';

import { installFirefoxExtension } from './firefox-extension-install';

test('the installed selenium-webdriver still provides the method used to load the extension', () => {
  // @types/selenium-webdriver lags behind the package: it kept declaring
  // Options#addExtensions after selenium-webdriver 4.50 removed it, so the type
  // check passed and only the browser lane failed. Check the real class instead.
  const prototype = firefox.Driver.prototype as unknown as Record<string, unknown>;
  assert.equal(typeof prototype.installWebExtension, 'function');
});

test('installFirefoxExtension passes the XPI and the install kind to the driver', async () => {
  const calls: unknown[][] = [];
  const driver = {
    installWebExtension(...args: unknown[]): Promise<unknown> {
      calls.push(args);
      return Promise.resolve({});
    },
  };

  await installFirefoxExtension(driver, '/tmp/openpath.xpi', { permanent: true });

  assert.deepEqual(calls, [['/tmp/openpath.xpi', { permanent: true }]]);
});

test('installFirefoxExtension names the missing method when the driver is too old', async () => {
  await assert.rejects(
    installFirefoxExtension({}, '/tmp/openpath.xpi', { permanent: true }),
    /does not provide installWebExtension/
  );
});
