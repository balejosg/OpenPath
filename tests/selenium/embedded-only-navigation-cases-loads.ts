/**
 * Embedded-only navigation. Cases about each way a learned host can be loaded as a page.
 */
import assert from 'node:assert';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import {
  askNativeHost,
  beacons,
  BLOCK_REASON,
  disableGuard,
  documentRequests,
  embeddedOnlyVerdict,
  enableGuard,
  eoUrl,
  nativeHostFiles,
  poll,
  sha256,
  token,
} from './embedded-only-navigation-support';
import { delay, optionalEnv } from './student-policy-env';
import {
  REPOSITORY_ROOT,
  type Context,
  NotCovered,
  type Details,
  screenSummary,
  expectBlocked,
  expectOpened,
  waitTabBlocked,
  guardMentionsInXpi,
} from './embedded-only-navigation-context';

export const DOWNLOAD_DIR = path.join(os.tmpdir(), 'eo-downloads');

export async function provenance(context: Context, details: Details): Promise<void> {
  const { binaryPath, manifestPath } = nativeHostFiles();
  const built = path.join(REPOSITORY_ROOT, 'linux/build-rust/openpath-native-host');
  const xpi = optionalEnv('OPENPATH_EXTENSION_PATH') ?? '';
  const capabilities = await context.student.getDriver().getCapabilities();
  details.firefoxVersion = capabilities.get('browserVersion');
  details.nativeManifest = manifestPath;
  details.installedHost = binaryPath;
  details.installedHostSha256 = sha256(binaryPath);
  details.checkoutHostSha256 = sha256(built);
  details.xpi = xpi;
  details.xpiSha256 = sha256(xpi);
  details.xpiGuardMentions = guardMentionsInXpi();
  const profile = capabilities.get('moz:profile') as string;
  const registry = JSON.parse(fs.readFileSync(path.join(profile, 'extensions.json'), 'utf8')) as {
    addons: { id: string; path?: string; version: string; active: boolean }[];
  };
  details.installedAddon = registry.addons.find(
    (addon) => addon.id === 'openpath-block-monitor@openpath'
  );
  details.hostPing = askNativeHost({ action: 'ping' });
  details.privateBrowsingAllowed = await context.browser.admin<boolean>(
    `return await browser.extension.isAllowedIncognitoAccess();`
  );
  assert.strictEqual(details.installedHostSha256, details.checkoutHostSha256);
  assert.ok(Number(details.xpiGuardMentions) > 0, 'the packaged extension has no guard');
}

export async function guardPresent(context: Context, details: Details): Promise<void> {
  const { hosts, browser } = context;
  const xpi = optionalEnv('OPENPATH_EXTENSION_PATH') ?? '';
  const ping = askNativeHost({ action: 'ping' });
  details.capabilities = ping.capabilities;
  assert.ok((ping.capabilities as string[]).includes('navigation-policy'));
  assert.ok(fs.existsSync(xpi));
  details.learned = embeddedOnlyVerdict(hosts.main);
  details.anchor = embeddedOnlyVerdict(browser.anchorHost);
  assert.strictEqual(details.learned, true);
  assert.strictEqual(details.anchor, false);
}

export async function resources(context: Context, details: Details): Promise<void> {
  const { browser, student, hosts } = context;
  await browser.freshTab();
  assert.strictEqual(
    await student.runCrossOriginFetchProbe(eoUrl(hosts.main, 'ping')),
    'ok',
    'fetch'
  );
  details.image = await student.runCrossOriginElementProbe(eoUrl(hosts.main, 'image.png'), 'image');
  details.script = await student.runCrossOriginElementProbe(
    eoUrl(hosts.main, 'script.js'),
    'script'
  );
  assert.strictEqual(details.image, 'ok');
  assert.strictEqual(details.script, 'ok');
  const id = `frame-${token()}`;
  await browser.driver.executeScript(
    `const f = document.createElement('iframe'); f.src = arguments[0]; document.body.appendChild(f);`,
    eoUrl(hosts.main, 'page', { id })
  );
  await poll(async () => (await beacons(id)).length > 0, 'the iframe page script');
  await delay(2000);
  assert.ok((await browser.currentUrl()).includes(browser.anchorHost), 'the page stayed');
}

export async function byUrl(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `url-${token()}`;
  await browser.get(eoUrl(hosts.main, 'page', { id }));
  details.screen = screenSummary(await expectBlocked(context, id, hosts.main));
}

export async function byLink(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `link-${token()}`;
  await browser.clickLink(eoUrl(hosts.main, 'page', { id }));
  const screen = await expectBlocked(context, id, hosts.main);
  details.screen = screenSummary(screen);
  assert.strictEqual(screen.origin, browser.anchorHost);
}

export async function byNewWindow(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `window-${token()}`;
  const known = await browser.driver.getAllWindowHandles();
  await browser.clickLink(eoUrl(hosts.main, 'page', { id }), '_blank');
  const opened = await poll(
    async () =>
      (await browser.driver.getAllWindowHandles()).find((handle) => !known.includes(handle)),
    'the new window'
  );
  await browser.driver.switchTo().window(opened);
  try {
    details.screen = screenSummary(await expectBlocked(context, id, hosts.main));
  } finally {
    await browser.driver.close();
    await browser.driver.switchTo().window(browser.testHandle);
  }
}

export async function privateWindow(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const allowed = await browser.admin<boolean>(
    `return await browser.extension.isAllowedIncognitoAccess();`
  );
  details.privateBrowsingAllowed = allowed;
  if (!allowed) {
    throw new NotCovered('the extension is not allowed in private windows in this session');
  }
  await browser.freshTab();
  const id = `private-${token()}`;
  const created = await browser.admin<{ windowId: number; tabId: number; incognito: boolean }>(
    `const w = await browser.windows.create({ incognito: true, url: args[0] });
     return { windowId: w.id, tabId: w.tabs[0].id, incognito: w.incognito };`,
    eoUrl(hosts.main, 'page', { id })
  );
  try {
    assert.strictEqual(created.incognito, true);
    const screen = await waitTabBlocked(context, created.tabId, 15_000);
    await delay(1500);
    details.screen = screenSummary(screen);
    assert.strictEqual(screen.error, BLOCK_REASON);
    assert.strictEqual(screen.domain, hosts.main);
    assert.strictEqual((await beacons(id)).length, 0, 'the page body rendered');
    assert.ok((await documentRequests(id)).length > 0);
  } finally {
    await browser.admin(`await browser.windows.remove(args[0]);`, created.windowId);
  }
}

export async function fromCache(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const id = `cache-${token()}`;
  const url = eoUrl(hosts.main, 'cached-page', { id });
  disableGuard();
  await browser.freshTab();
  await browser.clickLink(url);
  await expectOpened(context, id, url);
  await browser.get(browser.anchorUrl());
  enableGuard();
  await browser.clickLink(url);
  const screen = await browser.waitForBlocked();
  await delay(1500);
  details.screen = screenSummary(screen);
  details.documentRequests = (await documentRequests(id)).length;
  assert.strictEqual(screen.error, BLOCK_REASON);
  assert.strictEqual(screen.domain, hosts.main);
  assert.strictEqual(details.documentRequests, 1, 'the second visit came from the cache');
  assert.strictEqual((await beacons(id)).length, 1, 'the cached page rendered again');
}

export async function byRedirect(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `redirect-${token()}`;
  await browser.get(
    eoUrl(browser.anchorHost, 'redirect', {
      id: `hop-${token()}`,
      to: eoUrl(hosts.main, 'page', { id }),
    })
  );
  details.screen = screenSummary(await expectBlocked(context, id, hosts.main));
}

export async function documents(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const outcome: Details = {};
  details.finalUrls = outcome;
  for (const name of ['document.pdf', 'image.png', 'text.txt', 'data.json']) {
    await browser.freshTab();
    const id = `doc-${token()}`;
    const url = eoUrl(hosts.main, name, { id });
    await browser.get(url);
    await delay(3000);
    outcome[name] = await browser.currentUrl();
    assert.strictEqual(outcome[name], url, `${name} did not stay open`);
    assert.strictEqual((await documentRequests(id))[0]?.status, 200);
  }
}

export async function activeTypes(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  for (const name of ['image.svg', 'feed.rss', 'sheet.xsl']) {
    await browser.freshTab();
    const id = `active-${token()}`;
    await browser.get(eoUrl(hosts.main, name, { id }));
    details[name] = screenSummary(await expectBlocked(context, id, hosts.main));
  }
}

export async function attachment(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const anchor = await browser.currentUrl();
  const id = `dl-${token()}`;
  const file = path.join(DOWNLOAD_DIR, `eo-${id}.html`);
  await browser.clickLink(eoUrl(hosts.main, 'attachment', { id }));
  await poll(
    async () => fs.existsSync(file) && fs.statSync(file).size > 0,
    `the downloaded file (tab shows ${await browser.currentUrl()})`
  );
  await delay(3000);
  details.downloadedBytes = fs.statSync(file).size;
  details.finalUrl = await browser.currentUrl();
  assert.strictEqual(details.finalUrl, anchor);
  assert.strictEqual((await beacons(id)).length, 0);
}

export async function formPost(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `post-${token()}`;
  await browser.submitForm(eoUrl(hosts.main, 'post', { id }), 'sent-value');
  details.screen = screenSummary(await expectBlocked(context, id, hosts.main));
  const [received] = await documentRequests(id);
  details.received = { method: received?.method, body: received?.body };
  assert.strictEqual(received?.method, 'POST');
  assert.strictEqual(received.body, 'field=sent-value');
}

export async function formPostNoContent(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const anchor = await browser.currentUrl();
  const id = `post204-${token()}`;
  await browser.submitForm(eoUrl(hosts.main, 'post-204', { id }), 'sent-value');
  await poll(async () => (await documentRequests(id)).length > 0, 'the POST to arrive');
  await delay(3000);
  details.body = (await documentRequests(id))[0]?.body;
  details.finalUrl = await browser.currentUrl();
  assert.strictEqual(details.body, 'field=sent-value');
  assert.strictEqual(details.finalUrl, anchor);
  assert.strictEqual(
    await browser.driver.executeScript<string>('return window.__eoMarker;'),
    'same document'
  );
}

export async function redirectHop(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `through-${token()}`;
  const target = eoUrl(browser.anchorHost, 'page', { id });
  const hop = `hop-${token()}`;
  await browser.get(eoUrl(hosts.main, 'redirect', { id: hop, to: target }));
  await expectOpened(context, id, target);
  details.finalUrl = await browser.currentUrl();
  assert.strictEqual((await documentRequests(hop))[0]?.status, 302);
}

export async function multipleChoices(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `multiple-${token()}`;
  await browser.get(eoUrl(hosts.main, 'multiple', { id }));
  details.screen = screenSummary(await expectBlocked(context, id, hosts.main));
  assert.strictEqual((await documentRequests(id))[0]?.status, 300);
}

export async function revalidation(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;

  const pageId = `reval-${token()}`;
  const pageUrl = eoUrl(hosts.main, 'revalidate-page', { id: pageId });
  disableGuard();
  await browser.freshTab();
  await browser.get(pageUrl);
  await expectOpened(context, pageId, pageUrl);
  await browser.get(browser.anchorUrl());
  enableGuard();
  await browser.get(pageUrl);
  const screen = await browser.waitForBlocked();
  await delay(1500);
  details.htmlScreen = screenSummary(screen);
  details.htmlStatuses = (await documentRequests(pageId)).map((entry) => entry.status);
  assert.strictEqual(screen.error, BLOCK_REASON);
  assert.deepStrictEqual(details.htmlStatuses, [200, 304]);
  assert.strictEqual((await beacons(pageId)).length, 1, 'the revalidated page rendered');

  const pdfId = `reval-pdf-${token()}`;
  const pdfUrl = eoUrl(hosts.main, 'revalidate.pdf', { id: pdfId });
  await browser.freshTab();
  await browser.get(pdfUrl);
  await delay(2000);
  await browser.get(browser.anchorUrl());
  await browser.get(pdfUrl);
  await delay(3000);
  details.pdfStatuses = (await documentRequests(pdfId)).map((entry) => entry.status);
  details.pdfFinalUrl = await browser.currentUrl();
  assert.deepStrictEqual(details.pdfStatuses, [200, 304]);
  assert.strictEqual(details.pdfFinalUrl, pdfUrl);
}

export async function viewSource(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `source-${token()}`;
  await browser.get(`view-source:${eoUrl(hosts.main, 'page', { id })}`);
  details.screen = screenSummary(await expectBlocked(context, id, hosts.main));
}
