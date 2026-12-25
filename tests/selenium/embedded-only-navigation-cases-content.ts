/**
 * Embedded-only navigation. Cases about contents Firefox shows without a response the extension can hold.
 */
import assert from 'node:assert';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { By } from 'selenium-webdriver';

import { installFirefoxExtension } from './firefox-extension-install';
import {
  beacons,
  BLOCK_REASON,
  Browser,
  disableGuard,
  documentRequests,
  enableGuard,
  eoUrl,
  fixtureLog,
  guardDiagnostics,
  nativeLogSize,
  parseBlockedScreen,
  poll,
  replaceNativeHost,
  stallingHostScript,
  token,
  type BlockedScreen,
} from './embedded-only-navigation-support';
import { delay, getFixturePort } from './student-policy-env';
import {
  type Context,
  type Details,
  screenSummary,
  expectBlocked,
  expectOpened,
  startNavigation,
  waitTabBlocked,
  openOtherSite,
  watchBlock,
  recordedVerdict,
} from './embedded-only-navigation-context';

// Longer than the extension waits for a navigation policy answer (10 s).
const STALL_MS = 13_000;

export const NAVIGATION_OBSERVER_ID = 'nav-observer@openpath.test';

async function openReaderView(context: Context, url: string): Promise<void> {
  const { browser } = context;
  const anchor = await browser.currentUrl();
  // Reader View is only reachable from the browser's own UI, as from the URL bar.
  assert.strictEqual(
    await browser.chrome<string>('return gBrowser.selectedBrowser.currentURI.spec;'),
    anchor,
    'the test tab is not the selected one'
  );
  await browser.chrome(
    `gBrowser.selectedBrowser.fixupAndLoadURIString(arguments[0], {
       triggeringPrincipal: Services.scriptSecurityManager.getSystemPrincipal() });`,
    `about:reader?url=${encodeURIComponent(url)}`
  );
}

async function visibleText(browser: Browser): Promise<string> {
  return browser.driver.executeScript<string>(
    `return (document.body?.textContent ?? '').replace(/\\s+/g, ' ');`
  );
}

export async function readerViewAllowed(context: Context, details: Details): Promise<void> {
  const { browser } = context;
  await browser.freshTab();
  const id = `reader-ok-${token()}`;
  await openReaderView(context, eoUrl(browser.anchorHost, 'article', { id }));
  await delay(9000);
  details.finalUrl = (await browser.tab(browser.testTabId)).url;
  const text = await visibleText(browser);
  details.articleVisible = text.includes('eo article title');
  assert.ok(String(details.finalUrl).startsWith('about:reader?url='), 'Reader View was replaced');
  assert.strictEqual(details.articleVisible, true);
}

export async function readerViewLearned(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `reader-${token()}`;
  const mark = nativeLogSize();
  await openReaderView(context, eoUrl(hosts.main, 'article', { id }));
  await delay(3000);
  const early = (await browser.tab(browser.testTabId)).url;
  if (early.startsWith('about:reader')) {
    details.articleShown = (await visibleText(browser)).includes('eo article title');
  }
  let screen: BlockedScreen | null = null;
  try {
    screen = await waitTabBlocked(context, browser.testTabId, 17_000);
  } catch {
    // Recorded below.
  }
  details.finalUrl = (await browser.tab(browser.testTabId)).url;
  details.serverRequests = (await documentRequests(id)).map((entry) => entry.path);
  details.guardEvents = guardDiagnostics(mark);
  details.screen = screen ? screenSummary(screen) : null;
  assert.ok(screen, `Reader View shows the learned page: ${String(details.finalUrl)}`);
  assert.strictEqual(screen.domain, hosts.main);
  assert.strictEqual(screen.error, BLOCK_REASON);
}

// Spellings a URL parser reads as the address they are made from.
const SPELLINGS: [name: string, spell: (url: string) => string][] = [
  ['leading space', (url) => ` ${url}`],
  ['leading tab', (url) => `\t${url}`],
  ['no slashes', (url) => url.replace('http://', 'http:')],
  ['one slash', (url) => url.replace('http://', 'http:/')],
  ['backslashes', (url) => url.replace('http://', 'http:\\\\')],
  ['upper-case scheme', (url) => url.replace('http://', 'HTTP://')],
  ['newline in the scheme', (url) => url.replace('http://', 'ht\ntp://')],
];

/**
 * Each spelling ends on the blocked screen, or Firefox refuses the address:
 * no article and no request to the server.
 */
export async function readerViewSpellings(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const open: string[] = [];
  for (const [name, spell] of SPELLINGS) {
    await browser.freshTab();
    const id = `reader-spelling-${token()}`;
    const url = eoUrl(hosts.main, 'article', { id });
    assert.notStrictEqual(spell(url), url, name);
    await openReaderView(context, spell(url));
    const screen = await waitTabBlocked(context, browser.testTabId, 10_000).catch(() => null);
    const finalUrl = (await browser.tab(browser.testTabId)).url;
    const articleShown = !screen && (await visibleText(browser)).includes('eo article title');
    const serverRequests = (await documentRequests(id)).length;
    details[name] = {
      finalUrl,
      articleShown,
      serverRequests,
      screen: screen ? screenSummary(screen) : null,
    };
    const blocked = screen?.error === BLOCK_REASON && screen.domain === hosts.main;
    // The blank address shows the tab left the page it was on.
    const refused = !screen && !articleShown && serverRequests === 0 && finalUrl === 'about:blank';
    if (!blocked && !refused) {
      open.push(name);
    }
  }
  assert.deepStrictEqual(open, [], 'spellings that are neither blocked nor refused');
}

export async function unknownContentType(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `unknown-${token()}`;
  const mark = nativeLogSize();
  const screen = await watchBlock(
    context,
    details,
    eoUrl(hosts.main, 'unknown-type', { id }),
    id,
    15_000
  );
  details.guardEvents = guardDiagnostics(mark);
  assert.ok(screen, `the page stayed: script ran ${String(details.pageScriptRuns)} time(s)`);
  assert.strictEqual(screen.domain, hosts.main);
  assert.strictEqual(screen.error, BLOCK_REASON);
  assert.strictEqual(details.pageScriptRuns, 0, 'the page was seen before it was blocked');
  assert.ok(Number(details.serverRequests) > 0, 'the server never received the page');
}

/** Loads text, then a page, then gives the page the text's URL; guard off. */
async function pageUnderTextUrl(
  context: Context,
  page: 'page' | 'cached-page'
): Promise<{ textUrl: string; pageId: string }> {
  const { browser, hosts } = context;
  disableGuard();
  await browser.freshTab();
  const textUrl = eoUrl(hosts.main, 'text.txt', { id: `rs-text-${token()}` });
  const pageId = `rs-${token()}`;
  const pageUrl = eoUrl(hosts.main, page, { id: pageId });
  await browser.get(textUrl);
  await delay(1000);
  await browser.get(pageUrl);
  await expectOpened(context, pageId, pageUrl);
  await browser.driver.executeScript(`history.replaceState(null, '', arguments[0]);`, textUrl);
  assert.strictEqual(await browser.currentUrl(), textUrl);
  // Let the extension see the policy that is off, so turning it on is a change.
  await delay(7000);
  return { textUrl, pageId };
}

export async function replacedState(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const { textUrl } = await pageUnderTextUrl(context, 'page');
  const mark = nativeLogSize();
  enableGuard();
  let screen: BlockedScreen | null = null;
  try {
    screen = await waitTabBlocked(context, browser.testTabId, 25_000);
  } catch {
    // Recorded below.
  }
  details.finalUrl = (await browser.tab(browser.testTabId)).url;
  details.guardEvents = guardDiagnostics(mark);
  if (!screen) {
    details.contentType = await browser.driver.executeScript<string>(
      'return document.contentType;'
    );
    details.pageStillThere = await browser.driver.executeScript<boolean>(
      `return document.getElementById('eo-page') !== null;`
    );
  }
  assert.ok(screen, `the page under ${textUrl} stayed open`);
  assert.strictEqual(screen.domain, hosts.main);
  assert.strictEqual(screen.error, BLOCK_REASON);
}

export async function replacedStateThenBack(context: Context, details: Details): Promise<void> {
  const { browser } = context;
  const { textUrl, pageId } = await pageUnderTextUrl(context, 'cached-page');
  await browser.get(browser.anchorUrl('second'));
  const mark = nativeLogSize();
  enableGuard();
  await delay(7000);
  await browser.driver.navigate().back();
  await delay(9000);
  details.finalUrl = (await browser.tab(browser.testTabId)).url;
  details.guardEvents = guardDiagnostics(mark);
  details.pageScriptRuns = (await beacons(pageId)).length;
  const screen = parseBlockedScreen(String(details.finalUrl));
  if (screen) {
    details.screen = screenSummary(screen);
    assert.strictEqual(screen.error, BLOCK_REASON);
    return;
  }
  // Firefox may load the text URL again instead of restoring the page.
  details.contentType = await browser.driver.executeScript<string>('return document.contentType;');
  details.pageRestored = await browser.driver.executeScript<boolean>(
    `return document.getElementById('eo-page') !== null;`
  );
  assert.strictEqual(details.pageRestored, false, '"back" restored the learned page');
  assert.strictEqual(details.finalUrl, textUrl, '"back" did not return to the entry');
  assert.strictEqual(details.contentType, 'text/plain');
  assert.strictEqual(details.pageScriptRuns, 1, '"back" ran the learned page again');
}

export async function textThenServiceWorker(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const id = `later-${token()}`;
  const url = eoUrl(hosts.main, 'sw-later', { id });
  disableGuard();
  await browser.freshTab();
  await browser.get(url);
  details.firstContentType = await browser.driver.executeScript<string>(
    'return document.contentType;'
  );
  assert.strictEqual(details.firstContentType, 'text/plain');
  await browser.get(eoUrl(hosts.main, 'sw-register', { id }));
  await poll(
    async () => (await browser.driver.getTitle()) === 'eo sw ready',
    'the service worker to control the page'
  );
  await browser.get(browser.anchorUrl());
  enableGuard();
  await delay(6000);
  const mark = nativeLogSize();
  const screen = await watchBlock(context, details, url, id, 15_000);
  details.answeredByWorker =
    (await documentRequests(id)).filter((entry) => entry.path === '/eo/sw-later').length === 1;
  details.guardEvents = guardDiagnostics(mark);
  assert.strictEqual(details.answeredByWorker, true, 'the worker did not answer the navigation');
  assert.ok(screen, `the page stayed: script ran ${String(details.pageScriptRuns)} time(s)`);
  assert.strictEqual(screen.domain, hosts.main);
  // It may have been on screen for an instant.
  assert.strictEqual(screen.error, BLOCK_REASON);
}

export async function stalledPolicyQuery(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const flag = path.join(os.tmpdir(), `eo-stall-${token()}`);
  const restore = replaceNativeHost((real) => stallingHostScript(real, flag));
  try {
    // The guard must be working through this host before it stalls.
    await delay(8000);
    await browser.freshTab();
    const control = `stall-control-${token()}`;
    await browser.get(eoUrl(hosts.main, 'page', { id: control }));
    await expectBlocked(context, control, hosts.main);

    await browser.freshTab();
    const id = `stall-${token()}`;
    const url = eoUrl(hosts.main, 'page', { id });
    const mark = nativeLogSize();
    fs.writeFileSync(flag, 'stalled\n');
    const startedAt = await startNavigation(context, url);
    const rendered = await poll(async () => (await beacons(id))[0], 'the page to pass', 12_000);
    details.pagePassedAfterMs = rendered.at - startedAt;
    await delay(Math.max(0, startedAt + STALL_MS - Date.now()));
    fs.rmSync(flag, { force: true });
    const recoveredAt = Date.now();
    let screen: BlockedScreen | null = null;
    try {
      screen = await waitTabBlocked(context, browser.testTabId, 30_000);
      details.replacedAfterRecoveryMs = Date.now() - recoveredAt;
    } catch {
      // Recorded below.
    }
    details.finalUrl = (await browser.tab(browser.testTabId)).url;
    details.guardEvents = guardDiagnostics(mark);
    details.verdictAfterRecovery = recordedVerdict(hosts.main);
    await browser.freshTab();
    const next = `stall-next-${token()}`;
    await startNavigation(context, eoUrl(hosts.main, 'page', { id: next }));
    const nextScreen = await waitTabBlocked(context, browser.testTabId, 20_000).catch(() => null);
    details.nextNavigationAfterRecovery = nextScreen ? nextScreen.error : 'opened';
    assert.ok(screen, 'the page was still open 30 s after the host recovered');
    assert.strictEqual(screen.error, BLOCK_REASON);
    assert.strictEqual(screen.domain, hosts.main);
  } finally {
    fs.rmSync(flag, { force: true });
    restore();
  }
}

/** Records what Firefox does; it cannot say what a student would choose. */
export async function beforeUnload(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const driver = browser.driver;
  disableGuard();
  await browser.freshTab();
  const unloadTab = await driver.getWindowHandle();
  const id = `unload-${token()}`;
  const url = eoUrl(hosts.main, 'unload', { id });
  await browser.get(url);
  await expectOpened(context, id, url);
  await driver.findElement(By.id('eo-unload')).click();
  details.userActivation = await driver.executeScript<boolean>(
    'return navigator.userActivation.hasBeenActive;'
  );
  const controlTab = await browser.admin<number>(
    'return (await browser.tabs.create({ url: args[0], active: false })).id;',
    eoUrl(hosts.main, 'page', { id: `unload-control-${token()}` })
  );
  const prompt = async (): Promise<string | null> => {
    try {
      return await driver.switchTo().alert().getText();
    } catch {
      return null;
    }
  };
  // Let the extension see the policy that is off, so turning it on is a change.
  await delay(7000);
  // The prompt belongs to this tab, and no window can be switched while it is open.
  await driver.switchTo().window(unloadTab);
  const mark = nativeLogSize();
  const startedAt = Date.now();
  enableGuard();
  let text: string | null = null;
  while (Date.now() - startedAt < 25_000) {
    text = await prompt();
    if (text !== null) {
      break;
    }
    // The prompt can open while this asks; the next round then sees it.
    if (parseBlockedScreen(await driver.getCurrentUrl().catch(() => ''))) {
      break;
    }
    await delay(500);
  }
  details.promptShown = text !== null;
  details.promptText = text;
  if (text === null) {
    details.withoutPrompt = {
      url: (await browser.tab(browser.testTabId)).url,
      controlTabUrl: (await browser.tab(controlTab)).url,
      blockedList: await browser.blockedDomains(browser.testTabId),
      window: await browser.chrome(
        `const shown = gBrowser.selectedBrowser;
         return { url: shown.currentURI.spec,
           dialogs: gBrowser.getTabDialogBox(shown).getContentDialogManager()._dialogs.length };`
      ),
    };
  }
  if (text !== null) {
    await driver.switchTo().alert().dismiss();
    await delay(15_000);
    details.afterStay = {
      url: (await browser.tab(browser.testTabId)).url,
      promptOpenAgain: (await prompt()) !== null,
      pageStillThere: await driver.executeScript<boolean>(
        `return document.getElementById('eo-unload') !== null;`
      ),
      blockedList: await browser.blockedDomains(browser.testTabId),
      controlTabUrl: (await browser.tab(controlTab)).url,
    };
    if (await prompt()) {
      await driver.switchTo().alert().accept();
    }
  }
  details.guardEvents = guardDiagnostics(mark);
  await browser.admin('await browser.tabs.remove(args[0]).catch(() => undefined);', controlTab);
  // Leave the tab, so that a later prompt cannot hold up the next case.
  await driver
    .executeScript('setTimeout(() => location.assign("about:blank"), 0);')
    .catch(() => {});
  await delay(1000);
  if ((await prompt()) !== null) {
    await driver.switchTo().alert().accept();
  }
}

function writeNavigationObserverExtension(run: string): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'eo-observer-'));
  const fixtureLogUrl = `http://127.0.0.1:${getFixturePort()}/eo/timing`;
  fs.writeFileSync(
    path.join(dir, 'manifest.json'),
    JSON.stringify({
      manifest_version: 2,
      name: 'navigation observer',
      version: '1.0',
      browser_specific_settings: { gecko: { id: NAVIGATION_OBSERVER_ID } },
      permissions: ['webNavigation', 'webRequest', '<all_urls>'],
      background: { scripts: ['background.js'] },
    })
  );
  fs.writeFileSync(
    path.join(dir, 'background.js'),
    `const report = (kind, raw) => {
  const url = new URL(raw);
  if (url.protocol !== 'http:' || url.hostname === '127.0.0.1') return;
  fetch('${fixtureLogUrl}?id=${run}&kind=' + kind + '&host=' + url.hostname + '&path=' + url.pathname);
};
browser.webNavigation.onBeforeNavigate.addListener((d) => {
  if (d.frameId === 0) report('beforeNavigate', d.url);
});
browser.webRequest.onBeforeRedirect.addListener(
  (d) => report('beforeRedirect', d.redirectUrl),
  { urls: ['<all_urls>'], types: ['main_frame'] }
);
`
  );
  return dir;
}

export async function redirectBeforeNavigate(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  let run = `observe-${token()}`;
  await installFirefoxExtension(browser.driver, writeNavigationObserverExtension(run), {
    permanent: false,
  });
  await delay(2000);
  const observe = async (name: string, sourceHost: string): Promise<void> => {
    const target = eoUrl(hosts.main, 'text.txt', { id: `${name}-${run}` });
    await browser.get(eoUrl(sourceHost, 'redirect', { id: `hop-${name}-${run}`, to: target }));
    await delay(3000);
    assert.strictEqual(await browser.currentUrl(), target);
    const events = (await fixtureLog(run))
      .filter((entry) => entry.path === '/eo/timing')
      .map(
        (entry) => `${entry.query.kind ?? ''} ${entry.query.host ?? ''}${entry.query.path ?? ''}`
      );
    details[name] = {
      sourceHost,
      events,
      firedForRedirectTarget: events.includes(`beforeNavigate ${hosts.main}/eo/text.txt`),
    };
  };
  await browser.freshTab();
  await observe('sameSite', browser.anchorHost);
  const otherHost = await openOtherSite(context);
  // Only the events of the second redirect are read below.
  run = `observe-${token()}`;
  await installFirefoxExtension(browser.driver, writeNavigationObserverExtension(run), {
    permanent: false,
  });
  await delay(2000);
  await observe('crossSite', otherHost);
}
