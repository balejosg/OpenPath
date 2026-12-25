/**
 * Embedded-only navigation. Cases about what changes around a tab: learning, approval, history and held responses.
 */
import assert from 'node:assert';

import { By } from 'selenium-webdriver';

import {
  beacons,
  BLOCK_REASON,
  disableGuard,
  documentRequests,
  enableGuard,
  eoUrl,
  guardDiagnostics,
  nativeLogSize,
  parseBlockedScreen,
  poll,
  randomHost,
  token,
} from './embedded-only-navigation-support';
import { submitBlockedScreenRequest } from './student-policy-driver-browser';
import { delay } from './student-policy-env';
import {
  SLOW_ANSWER_MS,
  type CaseBody,
  type Context,
  type Details,
  screenSummary,
  expectBlocked,
  expectOpened,
  startNavigation,
  waitTabBlocked,
  withSlowHost,
} from './embedded-only-navigation-context';

// Late, but inside the 4 s the extension holds a response.
const HELD_ANSWER_MS = 3000;

// Long enough to stop a reload before it is answered.
const STALLED_ANSWER_MS = 8000;

// The extension lets a held response through after this long.
const HOLD_LIMIT_MS = 4000;

export async function approval(context: Context, details: Details): Promise<void> {
  const { browser, student, client, hosts, groupId } = context;
  const host = hosts.approval;
  await browser.freshTab();
  const before = `before-${token()}`;
  await browser.get(eoUrl(host, 'page', { id: before }));
  await expectBlocked(context, before, host);
  details.requestStatus = await submitBlockedScreenRequest(student, {
    reason: 'needed for class',
    timeoutMs: 15_000,
  });
  const request = await client.findPendingRequestByDomain(host);
  details.requestDomain = request.domain;
  try {
    await client.approveRequest(request.id, groupId);
    await student.forceLocalUpdate();
    await student.assertWhitelistContains(host);
    const mark = nativeLogSize();
    await browser.freshTab();
    const after = `after-${token()}`;
    const url = eoUrl(host, 'page', { id: after });
    await browser.get(url);
    await expectOpened(context, after, url);
    await delay(7000);
    assert.strictEqual(await browser.currentUrl(), url, 'the approved page was replaced later');
    assert.strictEqual((await documentRequests(after)).length, 1, 'one load was enough');
    // By tab: the event of the blocked page above reaches the host log late.
    details.guardEventsAfterApproval = guardDiagnostics(mark).filter(
      (event) => event.tabId === browser.testTabId
    );
    assert.deepStrictEqual(details.guardEventsAfterApproval, []);

    const source = `source-ok-${token()}`;
    const sourceUrl = `view-source:${eoUrl(host, 'page', { id: source })}`;
    await browser.freshTab();
    await browser.get(sourceUrl);
    await delay(3000);
    details.viewSourceAfterApproval = await browser.currentUrl();
    assert.strictEqual(details.viewSourceAfterApproval, sourceUrl);
  } finally {
    await client.deleteGroupRuleByValue(groupId, 'whitelist', host);
    await student.forceLocalUpdate();
  }
}

export async function openTabs(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  disableGuard();
  await browser.freshTab();
  const pageId = `tab-${token()}`;
  const pageUrl = eoUrl(hosts.main, 'page', { id: pageId });
  const pdfId = `tab-${token()}`;
  const imageId = `tab-${token()}`;
  const pdfUrl = eoUrl(hosts.main, 'document.pdf', { id: pdfId });
  const imageUrl = eoUrl(hosts.main, 'image.png', { id: imageId });
  await browser.get(pageUrl);
  await expectOpened(context, pageId, pageUrl);
  const others: number[] = [];
  for (const url of [pdfUrl, imageUrl]) {
    others.push(
      await browser.admin<number>(
        `return (await browser.tabs.create({ url: args[0], active: false })).id;`,
        url
      )
    );
  }
  try {
    // One reconciliation cycle with the guard off.
    await delay(7000);
    assert.strictEqual((await browser.tab(browser.testTabId)).url, pageUrl);
    const mark = nativeLogSize();
    const startedAt = Date.now();
    enableGuard();
    const screen = await waitTabBlocked(context, browser.testTabId, 25_000);
    details.blockedAfterMs = Date.now() - startedAt;
    details.screen = screenSummary(screen);
    assert.strictEqual(screen.error, BLOCK_REASON);
    assert.strictEqual(screen.domain, hosts.main);
    await delay(8000);
    details.pdfTab = (await browser.tab(others[0] ?? -1)).url;
    details.imageTab = (await browser.tab(others[1] ?? -1)).url;
    details.guardEvents = guardDiagnostics(mark);
    details.pdfRequests = (await documentRequests(pdfId)).length;
    details.imageRequests = (await documentRequests(imageId)).length;
    assert.strictEqual(details.pdfTab, pdfUrl);
    assert.strictEqual(details.imageTab, imageUrl);
    assert.strictEqual(details.pdfRequests, 1, 'the PDF was loaded again');
    assert.strictEqual(details.imageRequests, 1, 'the image was loaded again');
  } finally {
    for (const tabId of others) {
      await browser.admin(`await browser.tabs.remove(args[0]);`, tabId);
    }
  }
}

export async function backFromHistory(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  disableGuard();
  await browser.freshTab();
  const id = `back-${token()}`;
  const url = eoUrl(hosts.main, 'page', { id });
  await browser.get(url);
  await expectOpened(context, id, url);
  await browser.get(browser.anchorUrl('second'));
  enableGuard();
  await delay(1000);
  const mark = nativeLogSize();
  await browser.driver.navigate().back();
  const screen = await browser.waitForBlocked();
  await delay(2000);
  details.screen = screenSummary(screen);
  details.scriptRuns = (await beacons(id)).length;
  details.documentRequests = (await documentRequests(id)).length;
  details.guardEvents = guardDiagnostics(mark);
  assert.strictEqual(screen.error, BLOCK_REASON);
  assert.strictEqual(screen.domain, hosts.main);
  assert.strictEqual(details.scriptRuns, 1, '"back" ran the learned page again');
}

export async function backAfterReconciliation(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  disableGuard();
  const anchor = await browser.freshTab();
  const id = `history-${token()}`;
  const url = eoUrl(hosts.main, 'page', { id });
  await browser.get(url);
  await expectOpened(context, id, url);
  enableGuard();
  const screen = await browser.waitForBlocked(25_000);
  details.screen = screenSummary(screen);
  assert.strictEqual(screen.error, BLOCK_REASON);
  await delay(1000);
  await browser.driver.navigate().back();
  await delay(8000);
  details.afterOneBack = await browser.currentUrl();
  assert.strictEqual(details.afterOneBack, anchor);
}

// What the browser is asked for while the file is on screen, to be stopped.
const INTERRUPTED = {
  reload: 'gBrowser.selectedBrowser.reload();',
  // The same address asked for anew, as with Enter in the address bar.
  load: `gBrowser.selectedBrowser.fixupAndLoadURIString(gBrowser.selectedBrowser.currentURI.spec, {
           triggeringPrincipal: Services.scriptSecurityManager.getSystemPrincipal(),
           loadFlags: Ci.nsIWebNavigation.LOAD_FLAGS_BYPASS_CACHE });`,
};

/**
 * A learned file on screen, a request for it stopped before the answer, an
 * allowed page that rewrites its own URL `rewrites` times, then "back".
 *
 * Firefox drops the document from its history after a stopped reload, so "back"
 * then loads the file anew. After a stopped load it shows the kept document,
 * which is the case with no response for the extension to read.
 */
export function fileThenBack(
  kind: 'image.png' | 'text.txt',
  interrupt: keyof typeof INTERRUPTED,
  rewrites = 0
): CaseBody {
  return async (context, details) => {
    const { browser, hosts } = context;
    const loading = (): Promise<boolean> =>
      browser.chrome<boolean>('return gBrowser.selectedBrowser.webProgress.isLoadingDocument;');
    await browser.freshTab();
    const id = `file-back-${token()}`;
    const url = eoUrl(hosts.main, kind, {
      id,
      cache: '1',
      stallAt: '2',
      stallMs: String(STALLED_ANSWER_MS),
    });
    const mark = nativeLogSize();
    details.tabId = browser.testTabId;
    details.startedAt = Date.now();
    await browser.get(url);
    await delay(2000);
    assert.strictEqual(await browser.currentUrl(), url, 'the file did not open');

    await browser.chrome(INTERRUPTED[interrupt]);
    await poll(
      async () => (await documentRequests(id)).length === 2,
      'the second request to reach the server',
      5000
    );
    assert.strictEqual(await loading(), true, 'the request was answered already');
    await browser.chrome('gBrowser.selectedBrowser.stop();');
    await delay(1000);
    assert.strictEqual(await loading(), false, 'the request was not stopped');
    assert.strictEqual(await browser.currentUrl(), url, 'the stopped request left the file');
    await browser.driver.executeScript(
      `document.documentElement.setAttribute('data-eo-kept', 'yes');`
    );

    await browser.get(browser.anchorUrl('second'));
    await browser.driver.executeScript(
      `for (let n = 0; n < arguments[0]; n++) {
         history.replaceState(null, '', '/eo/anchor?id=rewritten&n=' + n);
       }`,
      rewrites
    );
    await delay(2000);
    await browser.driver.navigate().back();
    await delay(8000);
    details.finalUrl = (await browser.tab(browser.testTabId)).url;
    details.serverRequests = (await documentRequests(id)).length;
    details.allGuardEvents = guardDiagnostics(mark);
    // The control page of an earlier case can report late, from its own tab.
    details.guardEvents = guardDiagnostics(mark).filter(
      (event) => event.tabId === browser.testTabId && event.host === hosts.main
    );
    const screen = parseBlockedScreen(String(details.finalUrl));
    if (screen) {
      details.screen = screenSummary(screen);
    }
    assert.strictEqual(details.finalUrl, url, '"back" did not show the file');
    details.contentType = await browser.driver.executeScript<string>(
      'return document.contentType;'
    );
    assert.strictEqual(details.contentType, kind === 'image.png' ? 'image/png' : 'text/plain');
    assert.deepStrictEqual(details.guardEvents, []);
    details.sameDocument = await browser.driver.executeScript<boolean>(
      `return document.documentElement.getAttribute('data-eo-kept') === 'yes';`
    );
    if (interrupt === 'load') {
      // Otherwise the file was loaded anew and the case says nothing about "back".
      assert.strictEqual(details.sameDocument, true, '"back" did not show the kept document');
    }

    // The rule was in force all along: a page of the same host is blocked.
    const control = `file-back-control-${token()}`;
    await browser.get(eoUrl(hosts.main, 'page', { id: control }));
    await expectBlocked(context, control, hosts.main);
  };
}

export async function serviceWorker(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const id = `sw-${token()}`;
  disableGuard();
  await browser.freshTab();
  await browser.get(eoUrl(hosts.main, 'sw-register', { id }));
  await poll(
    async () => (await browser.driver.getTitle()) === 'eo sw ready',
    'the service worker to control the page'
  );
  await browser.get(browser.anchorUrl());
  enableGuard();
  await delay(6000);
  const mark = nativeLogSize();
  const startedAt = await startNavigation(context, eoUrl(hosts.main, 'sw-target', { id }));
  const screen = await waitTabBlocked(context, browser.testTabId, 15_000, 20);
  const blockedAt = Date.now();
  await delay(2000);
  const rendered = await beacons(id);
  details.screen = screenSummary(screen);
  details.blockedAfterMs = blockedAt - startedAt;
  details.pageScriptRuns = rendered.length;
  details.visibleMsFromPageScript = rendered[0] ? blockedAt - rendered[0].at : null;
  details.answeredByWorker = !(await documentRequests(id)).some(
    (entry) => entry.path === '/eo/sw-target'
  );
  details.guardEvents = guardDiagnostics(mark);
  assert.strictEqual(details.answeredByWorker, true, 'the worker did not answer the navigation');
  assert.strictEqual(screen.error, BLOCK_REASON);
  assert.strictEqual(screen.domain, hosts.main);
  assert.strictEqual((await browser.tab(browser.testTabId)).url, screen.url);
}

/** The navigation is under way and held: asked of the server, nothing shown. */
async function assertHeld(context: Context, id: string, shownUrl: string): Promise<void> {
  const tab = await context.browser.tab(context.browser.testTabId);
  assert.strictEqual((await beacons(id)).length, 0, 'the response was not held');
  assert.strictEqual((await documentRequests(id)).length, 1, 'the page was not requested once');
  assert.strictEqual(tab.url, shownUrl, 'the tab is already on the learned page');
}

export async function supersededHold(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  // The same URL issued again while the first response is held.
  await withSlowHost(HELD_ANSWER_MS, async () => {
    const before = await browser.freshTab();
    const again = `again-${token()}`;
    const url = eoUrl(hosts.main, 'page', { id: again });
    await startNavigation(context, url);
    await delay(1000);
    await assertHeld(context, again, before);
    await startNavigation(context, url);
    const screen = await waitTabBlocked(context, browser.testTabId, 20_000);
    await delay(6000);
    details.againScreen = screenSummary(screen);
    details.againServerRequests = (await documentRequests(again)).length;
    assert.strictEqual(screen.error, BLOCK_REASON);
    assert.strictEqual(screen.domain, hosts.main);
    assert.strictEqual(details.againServerRequests, 2, 'the second navigation was not loaded');
    assert.strictEqual((await beacons(again)).length, 0, 'the page ran');
  });

  // Leaving while the response is held; the answer arrives when nobody waits for it.
  await withSlowHost(SLOW_ANSWER_MS, async () => {
    const before = await browser.freshTab();
    const left = `left-${token()}`;
    const elsewhere = browser.anchorUrl('elsewhere');
    await startNavigation(context, eoUrl(hosts.main, 'page', { id: left }));
    await delay(1000);
    await assertHeld(context, left, before);
    await browser.navigateTab(browser.testTabId, elsewhere);
    await delay(16_000);
    details.elsewhereFinalUrl = (await browser.tab(browser.testTabId)).url;
    details.elsewhereBlockedList = await browser.blockedDomains(browser.testTabId);
    details.elsewhereServerRequests = (await documentRequests(left)).length;
    assert.strictEqual(details.elsewhereFinalUrl, elsewhere);
    assert.ok(
      !JSON.stringify(details.elsewhereBlockedList).includes(hosts.main),
      'the page left behind is listed as blocked'
    );
    assert.strictEqual((await beacons(left)).length, 0, 'the page left behind ran');
  });
}

export async function learnedJustNow(context: Context, details: Details): Promise<void> {
  const { browser, student } = context;
  const host = randomHost('dep');
  await browser.freshTab();
  const startedAt = Date.now();
  // The first fetch starts the learning; "applied" is the first one that succeeds.
  await poll(
    async () => (await student.runCrossOriginFetchProbe(eoUrl(host, 'ping'))) === 'ok',
    'resources from the new host',
    90_000,
    100
  );
  const appliedAt = Date.now();
  const id = `fresh-${token()}`;
  await startNavigation(context, eoUrl(host, 'page', { id }));
  details.host = host;
  details.appliedAfterMs = appliedAt - startedAt;
  details.navigatedAfterAppliedMs = Date.now() - appliedAt;
  details.screen = screenSummary(await expectBlocked(context, id, host));
  await student.assertWhitelistMissing(host);
}

export async function lateVerdictOnPdf(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await withSlowHost(SLOW_ANSWER_MS, async () => {
    await browser.freshTab();
    const tabId = browser.testTabId;
    const id = `late-pdf-${token()}`;
    const url = eoUrl(hosts.main, 'document.pdf', { id });
    const mark = nativeLogSize();
    const startedAt = await startNavigation(context, url);
    await poll(
      async () =>
        (await browser.admin<boolean>(
          `const t = await browser.tabs.get(args[0]);
           return t.url === args[1] && t.status === 'complete';`,
          tabId,
          url
        )) || null,
      'the PDF to finish loading',
      12_000,
      100
    );
    details.shownAfterMs = Date.now() - startedAt;
    // Longer than the answer would take, had it been asked.
    await delay(SLOW_ANSWER_MS + 4000);
    details.finalUrl = (await browser.tab(tabId)).url;
    details.blockedList = await browser.blockedDomains(tabId);
    details.serverRequests = (await documentRequests(id)).length;
    assert.ok(Number(details.shownAfterMs) < HOLD_LIMIT_MS, 'the PDF was held');
    assert.strictEqual(details.finalUrl, url);
    assert.strictEqual(details.serverRequests, 1, 'the PDF was loaded again');
    assert.ok(
      !JSON.stringify(details.blockedList).includes(hosts.main),
      'the popup lists the PDF host as blocked'
    );

    // The same host and stand-in with a page: the late answer does block it.
    await browser.freshTab();
    const control = `late-control-${token()}`;
    const pageStartedAt = await startNavigation(
      context,
      eoUrl(hosts.main, 'page', { id: control })
    );
    const screen = await waitTabBlocked(context, browser.testTabId, 20_000);
    details.controlReplacedAfterMs = Date.now() - pageStartedAt;
    assert.strictEqual(screen.error, BLOCK_REASON);
    const ran = (await beacons(control))[0];
    assert.ok(ran && ran.at - pageStartedAt >= HOLD_LIMIT_MS - 500, 'the control was not held');
    await poll(
      () =>
        Promise.resolve(
          guardDiagnostics(mark).some(
            // The control's own tab: an earlier case's event can arrive after the mark.
            (event) => event.tabId === browser.testTabId && event.outcome === 'late-blocked'
          )
        ),
      'the late-blocked diagnostic of the control',
      30_000
    );
    details.guardEvents = guardDiagnostics(mark);
    assert.deepStrictEqual(
      // Not every event of the tab: a late one of the anchor page is not about the PDF.
      guardDiagnostics(mark).filter((event) => event.tabId === tabId && event.host === hosts.main),
      [],
      'the guard acted on the PDF tab'
    );
  });
}

export async function popupVerify(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `popup-${token()}`;
  await startNavigation(context, eoUrl(hosts.main, 'page', { id }));
  await expectBlocked(context, id, hosts.main);
  const driver = browser.driver;
  const known = await driver.getAllWindowHandles();
  // The popup reads the blocked list of the window's active tab when it loads.
  await browser.admin(
    `await browser.tabs.update(args[0], { active: true });
     await browser.tabs.create({
       url: browser.runtime.getURL('popup/popup.html'), active: false });
     await new Promise((resolve) => setTimeout(resolve, 3000));`,
    browser.testTabId
  );
  const popup = (await driver.getAllWindowHandles()).find((handle) => !known.includes(handle));
  assert.ok(popup, 'the popup did not open');
  await driver.switchTo().window(popup);
  try {
    await driver.findElement(By.id('btn-verify')).click();
    const entries = await poll(
      async () => {
        const found = await driver.executeScript<
          { domain: string; status: string; className: string }[]
        >(
          `return Array.from(document.querySelectorAll('#verify-list .verify-item'), (item) => ({
             domain: item.querySelector('.verify-domain').textContent,
             status: item.querySelector('.verify-status').textContent,
             className: item.querySelector('.verify-status').className }));`
        );
        return found.length > 0 ? found : null;
      },
      'the verification results',
      20_000
    );
    details.entries = entries;
    const entry = entries.find((candidate) => candidate.domain === hosts.main);
    assert.ok(entry, 'the blocked host is not in the verification results');
    assert.doesNotMatch(entry.status, /permitido|allowed/i);
    assert.doesNotMatch(entry.className, /status-allowed/);
    assert.match(entry.status, /solo dentro|only inside/i);
  } finally {
    await driver.close();
    await driver.switchTo().window(browser.testHandle);
  }
}
