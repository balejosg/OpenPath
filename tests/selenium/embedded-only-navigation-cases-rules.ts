/**
 * Embedded-only navigation. Cases about what suspends the rule, what outranks it and what survives without the host.
 */
import assert from 'node:assert';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';

import {
  askNativeHost,
  beacons,
  BLOCK_REASON,
  clearFailOpenStatus,
  declarePortalDomains,
  disableGuard,
  documentRequests,
  embeddedOnlyVerdict,
  enableGuard,
  eoUrl,
  guardDiagnostics,
  HEALTH_STATUS,
  KILL_SWITCH,
  nativeHostFiles,
  nativeLogSize,
  parseBlockedScreen,
  pauseUnits,
  poll,
  PORTAL_DOMAINS_CONF,
  PORTAL_MARKER,
  removePortalMarker,
  replaceNativeHost,
  sh,
  sha256,
  stoppedHostScript,
  succeeds,
  token,
  writeFailOpenStatus,
  writePortalMarker,
} from './embedded-only-navigation-support';
import { delay } from './student-policy-env';
import {
  SLOW_ANSWER_MS,
  type Context,
  type Details,
  screenSummary,
  expectBlocked,
  expectOpened,
  startNavigation,
  waitTabBlocked,
  guardMentionsInXpi,
  withGroupRule,
  withSlowHost,
  assertResolvesToFixture,
  watchBlock,
  recordedVerdict,
  withRecordingHost,
  navigationDiagnostics,
} from './embedded-only-navigation-context';

const STUDENT_USER = 'eostudent';

export async function portalDeclared(context: Context, details: Details): Promise<void> {
  const { browser, student, hosts } = context;
  const host = hosts.portal;
  const undo = declarePortalDomains([host]);
  try {
    await student.forceLocalUpdate();
    details.published = fs.readFileSync(PORTAL_DOMAINS_CONF, 'utf8');
    details.publishedStat = sh(`stat -c '%a %U:%G' ${PORTAL_DOMAINS_CONF}`).trim();
    assert.ok(String(details.published).split('\n').includes(host));
    await browser.freshTab();
    const id = `portal-${token()}`;
    const url = eoUrl(host, 'page', { id });
    await browser.get(url);
    await expectOpened(context, id, url);
  } finally {
    undo();
    await student.forceLocalUpdate();
  }
  details.afterRemoval = fs.existsSync(PORTAL_DOMAINS_CONF)
    ? fs.readFileSync(PORTAL_DOMAINS_CONF, 'utf8')
    : 'file removed';
  assert.ok(!String(details.afterRemoval).split('\n').includes(host));
  await browser.freshTab();
  const id = `portal-off-${token()}`;
  await browser.get(eoUrl(host, 'page', { id }));
  details.screenAfterRemoval = screenSummary(await expectBlocked(context, id, host));
}

/** Opens while `apply` holds and is blocked again after `revert`. */
async function opensOnlyWhile(
  context: Context,
  details: Details,
  apply: () => void,
  revert: () => void
): Promise<void> {
  const { browser, hosts } = context;
  apply();
  try {
    await browser.freshTab();
    const id = `open-${token()}`;
    const url = eoUrl(hosts.main, 'page', { id });
    await browser.get(url);
    await expectOpened(context, id, url);
    details.openedWhileActive = true;
  } finally {
    revert();
  }
  await browser.freshTab();
  const id = `closed-${token()}`;
  await browser.get(eoUrl(hosts.main, 'page', { id }));
  details.screenAfter = screenSummary(await expectBlocked(context, id, hosts.main));
}

export async function portalInProgress(context: Context, details: Details): Promise<void> {
  const resume = pauseUnits(['captive-portal-detector.timer', 'captive-portal-detector.service']);
  try {
    await opensOnlyWhile(
      context,
      details,
      () => {
        details.marker = writePortalMarker();
      },
      removePortalMarker
    );
  } finally {
    resume();
  }
}

export async function failOpen(context: Context, details: Details): Promise<void> {
  const resume = pauseUnits(['dnsmasq-watchdog.timer', 'dnsmasq-watchdog.service']);
  try {
    await opensOnlyWhile(context, details, writeFailOpenStatus, () => {
      // An activation of the firewall clears the status: tell that from the rule failing.
      details.statusAtEnd = healthStatus();
      details.firewallActivations = firewallActivations();
      clearFailOpenStatus();
    });
  } finally {
    resume();
  }
}

export async function killSwitch(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const session = (await browser.driver.getSession()).getId();
  const page = (label: string): { id: string; url: string } => {
    const id = `${label}-${token()}`;
    return { id, url: eoUrl(hosts.main, 'page', { id }) };
  };

  enableGuard();
  await browser.freshTab();
  const first = page('ks-on');
  await browser.get(first.url);
  await expectBlocked(context, first.id, hosts.main);

  disableGuard();
  await browser.freshTab();
  const second = page('ks-off');
  await browser.get(second.url);
  await expectOpened(context, second.id, second.url);
  // The extension looks for a new policy version every 5 s.
  await delay(7000);

  const startedAt = Date.now();
  enableGuard();
  const screen = await browser.waitForBlocked(25_000);
  details.openTabReconciledAfterMs = Date.now() - startedAt;
  assert.strictEqual(screen.error, BLOCK_REASON);

  await browser.freshTab();
  const third = page('ks-again');
  await browser.get(third.url);
  await expectBlocked(context, third.id, hosts.main);
  assert.strictEqual((await browser.driver.getSession()).getId(), session);
  details.sameBrowserSession = true;
}

export async function blockedSubdomainWins(context: Context, details: Details): Promise<void> {
  const { browser, student, hosts } = context;
  const host = hosts.subdomainRule;
  await withGroupRule(
    context,
    'blocked_subdomain',
    host,
    () => student.refreshBlockedSubdomainRules(),
    async () => {
      await browser.freshTab();
      const id = `subrule-${token()}`;
      await browser.get(eoUrl(host, 'page', { id }));
      const screen = await browser.waitForBlocked();
      await delay(1500);
      details.screen = screenSummary(screen);
      assert.match(String(screen.error), /^BLOCKED_SUBDOMAIN_POLICY:/);
      assert.strictEqual(screen.domain, host);
      assert.strictEqual((await beacons(id)).length, 0);
    }
  );
}

export async function blockedPathWins(context: Context, details: Details): Promise<void> {
  const { browser, student, hosts } = context;
  const host = hosts.pathRule;
  await withGroupRule(
    context,
    'blocked_path',
    `${host}/eo/page*`,
    () => student.refreshBlockedPathRules(),
    async () => {
      await browser.freshTab();
      const id = `pathrule-${token()}`;
      await browser.get(eoUrl(host, 'page', { id }));
      const screen = await browser.waitForBlocked();
      await delay(1500);
      details.blockedPathScreen = screenSummary(screen);
      assert.match(String(screen.error), /^BLOCKED_PATH_POLICY:/);
      assert.strictEqual(screen.domain, host);
      assert.strictEqual((await beacons(id)).length, 0);

      // Another path of the same host keeps the embedded-only reason.
      await browser.freshTab();
      await browser.get(eoUrl(host, 'anchor', { id: `other-${token()}` }));
      const other = await browser.waitForBlocked();
      details.otherPathScreen = screenSummary(other);
      assert.strictEqual(other.error, BLOCK_REASON);
    }
  );
}

export async function allowedPathWins(context: Context, details: Details): Promise<void> {
  const { browser, client, student, groupId, hosts } = context;
  const host = hosts.allowedPath;
  await withGroupRule(
    context,
    'allowed_path',
    `${host}/eo/page*`,
    async () => {
      // The extension reloads its allowed-path rules when it is told to update.
      const response = await browser.admin<{ success?: boolean }>(
        `return await browser.runtime.sendMessage({ action: 'triggerWhitelistUpdate' });`
      );
      assert.strictEqual(response.success, true, JSON.stringify(response));
    },
    async () => {
      await browser.freshTab();
      const id = `allowedpath-${token()}`;
      await browser.get(eoUrl(host, 'article', { id }));
      const screen = await browser.waitForBlocked();
      await delay(1500);
      details.otherPathScreen = screenSummary(screen);
      assert.match(String(screen.error), /^ALLOWED_PATH_POLICY:/);
      assert.strictEqual(screen.domain, host);
      assert.strictEqual((await beacons(id)).length, 0);

      // The path the rule allows does not make its domain one of the whitelist.
      await browser.freshTab();
      const allowed = `allowedpath-ok-${token()}`;
      await browser.get(eoUrl(host, 'page', { id: allowed }));
      details.allowedPathScreen = screenSummary(await expectBlocked(context, allowed, host));

      try {
        await client.createGroupRule(groupId, 'whitelist', host, 'embedded-only navigation');
        await student.forceLocalUpdate();
        await student.assertWhitelistContains(host);
        await browser.freshTab();
        const listed = `allowedpath-listed-${token()}`;
        const url = eoUrl(host, 'page', { id: listed });
        await browser.get(url);
        await expectOpened(context, listed, url);
      } finally {
        await client.deleteGroupRuleByValue(groupId, 'whitelist', host);
      }
    }
  );
}

export async function hostStopped(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const restore = replaceNativeHost(stoppedHostScript);
  try {
    assert.throws(() => askNativeHost({ action: 'ping' }), 'the host still answers');
    const startedAt = Date.now();
    await browser.freshTab();
    const id = `stopped-${token()}`;
    const url = eoUrl(browser.anchorHost, 'page', { id });
    await browser.get(url);
    await expectOpened(context, id, url);
    await delay(6000);
    assert.strictEqual(await browser.currentUrl(), url, 'the allowed page was replaced');
    details.allowedPagesMs = Date.now() - startedAt;

    await browser.freshTab();
    const learned = `stopped-learned-${token()}`;
    const learnedUrl = eoUrl(hosts.main, 'page', { id: learned });
    await browser.get(learnedUrl);
    await delay(6000);
    details.learnedHostFinalUrl = await browser.currentUrl();
    details.learnedHostScriptRuns = (await beacons(learned)).length;
    // Documented fail-open: without a host nothing says the page is learned.
    assert.strictEqual(details.learnedHostFinalUrl, learnedUrl);
    assert.strictEqual(details.learnedHostScriptRuns, 1);
  } finally {
    restore();
  }
}

export async function hostSlow(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  await withSlowHost(SLOW_ANSWER_MS, async () => {
    const anchorStartedAt = Date.now();
    await browser.freshTab();
    details.allowedPageLoadMs = Date.now() - anchorStartedAt;
    const mark = nativeLogSize();
    const id = `slow-${token()}`;
    const url = eoUrl(hosts.main, 'page', { id });
    const startedAt = await startNavigation(context, url);
    const timeline: string[] = [];
    details.timeline = timeline;
    let rendered: Awaited<ReturnType<typeof beacons>>[number] | undefined;
    let last = '';
    while (!rendered && Date.now() - startedAt < 12_000) {
      const tab = await browser.tab(browser.testTabId);
      const seen = `${tab.url.slice(0, 90)} requests=${String((await documentRequests(id)).length)}`;
      if (seen !== last) {
        timeline.push(`${String(Date.now() - startedAt)}ms ${seen}`);
        last = seen;
      }
      rendered = (await beacons(id))[0];
      await delay(200);
    }
    details.guardEvents = guardDiagnostics(mark);
    assert.ok(rendered, 'the page never ran while the answer was late');
    details.pagePassedAfterMs = rendered.at - startedAt;
    const screen = await waitTabBlocked(context, browser.testTabId, 20_000);
    details.replacedAfterMs = Date.now() - startedAt;
    details.screen = screenSummary(screen);
    // The extension hands its diagnostics to the host in batches, some seconds later.
    await poll(
      () =>
        Promise.resolve(
          guardDiagnostics(mark).some(
            // By tab: every case shares this host, and their events arrive late.
            // By host: the allowed page is held on this tab too.
            (event) =>
              event.tabId === browser.testTabId &&
              event.host === hosts.main &&
              event.outcome === 'late-blocked'
          )
        ),
      'the late-blocked diagnostic',
      30_000
    ).catch(() => undefined);
    details.guardEvents = guardDiagnostics(mark);
    assert.ok(rendered.at - startedAt >= 3500, 'the response was not held');
    assert.strictEqual(screen.error, BLOCK_REASON);
    assert.strictEqual(screen.domain, hosts.main);
    const outcomes = (details.guardEvents as { host?: string; outcome?: string; tabId?: number }[])
      .filter((event) => event.tabId === browser.testTabId && event.host === hosts.main)
      .map((event) => event.outcome);
    assert.ok(outcomes.includes('hold-timeout'), 'no hold-timeout diagnostic');
    assert.ok(outcomes.includes('late-blocked'), 'no late-blocked diagnostic');

    // One step back may land on the learned page again (it passes and is
    // replaced once more); record what happens.
    await browser.driver.switchTo().window(browser.testHandle);
    const history: string[] = [];
    details.urlsAfterEachBack = history;
    for (let step = 0; step < 3; step += 1) {
      await browser.driver.navigate().back();
      await delay(12_000);
      const current = await browser.currentUrl();
      history.push(current);
      if (current.includes(browser.anchorHost) && !parseBlockedScreen(current)) {
        break;
      }
    }
  });
}

function healthStatus(): string {
  return fs.existsSync(HEALTH_STATUS)
    ? fs.readFileSync(HEALTH_STATUS, 'utf8').replace(/\s+/g, ' ')
    : 'file removed';
}

function firewallActivations(): string[] {
  return execFileSync('sh', [
    '-c',
    "grep -h 'Activating restrictive firewall' /var/log/openpath.log | tail -3; date '+now %F %T'",
  ])
    .toString('utf8')
    .split('\n')
    .filter(Boolean)
    .map((line) => line.slice(0, 90));
}

export async function subdomainDirect(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const host = `r${token()}.${hosts.main}`;
  await assertResolvesToFixture(host);
  details.host = host;
  details.hostSaysEmbeddedOnly = recordedVerdict(host);
  await browser.freshTab();
  const id = `subdomain-${token()}`;
  const mark = nativeLogSize();
  const screen = await watchBlock(context, details, eoUrl(host, 'page', { id }), id, 20_000);
  details.guardEvents = guardDiagnostics(mark);
  assert.ok(screen, `the subdomain page stayed open: ${String(details.finalUrl)}`);
  assert.strictEqual(screen.domain, host);
  assert.strictEqual(screen.error, 'OPENPATH_NATIVE_POLICY_BLOCKED');
}

export async function subdomainByRedirect(
  context: Context,
  details: Details,
  openSource: (context: Context) => Promise<string>
): Promise<void> {
  const { browser, hosts } = context;
  const host = `r${token()}.${hosts.main}`;
  await assertResolvesToFixture(host);
  details.host = host;
  details.hostSaysEmbeddedOnly = recordedVerdict(host);
  const sourceHost = await openSource(context);
  details.sourceHost = sourceHost;
  const id = `subdomain-redirect-${token()}`;
  const url = eoUrl(sourceHost, 'redirect', {
    id: `hop-${token()}`,
    to: eoUrl(host, 'page', { id }),
  });
  const mark = nativeLogSize();
  const screen = await watchBlock(context, details, url, id, 20_000);
  details.guardEvents = guardDiagnostics(mark);
  details.productEvents = navigationDiagnostics(mark, host);
  if (!screen) {
    // Does a later policy change close it?
    disableGuard();
    await delay(7000);
    enableGuard();
    await delay(15_000);
    details.urlAfterPolicyChange = (await browser.tab(browser.testTabId)).url;
  }
  assert.ok(screen, `the redirected subdomain page stayed open: ${String(details.finalUrl)}`);
  assert.strictEqual(screen.domain, host);
  assert.ok(
    ['OPENPATH_NATIVE_POLICY_BLOCKED', 'POLICY_BLOCKED'].includes(String(screen.error)),
    `unexpected reason ${String(screen.error)}`
  );
}

/**
 * The limit of the contract: only the exact learned host is embedded-only, so a
 * redirect that stays on the site opens its subdomain, which no existing screen
 * check sees either, until the policy changes.
 */
export async function subdomainRedirectLimit(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const host = `r${token()}.${hosts.main}`;
  await assertResolvesToFixture(host);
  details.host = host;
  assert.strictEqual(embeddedOnlyVerdict(hosts.main), true);
  assert.strictEqual(embeddedOnlyVerdict(host), false);

  await browser.freshTab();
  const id = `subdomain-redirect-${token()}`;
  const target = eoUrl(host, 'page', { id });
  const mark = nativeLogSize();
  await startNavigation(
    context,
    eoUrl(browser.anchorHost, 'redirect', { id: `hop-${token()}`, to: target })
  );
  await poll(async () => (await beacons(id))[0], 'the redirected page to run', 12_000);
  await delay(20_000);
  details.finalUrl = (await browser.tab(browser.testTabId)).url;
  details.serverRequests = (await documentRequests(id)).length;
  details.pageScriptRuns = (await beacons(id)).length;
  details.productEvents = navigationDiagnostics(mark, host);
  details.guardEvents = guardDiagnostics(mark);
  assert.strictEqual(details.finalUrl, target);
  assert.strictEqual(details.serverRequests, 1);
  assert.strictEqual(details.pageScriptRuns, 1);
  // The commit was reported, so the missing onBeforeNavigate is not a late batch.
  assert.ok((details.productEvents as string[]).includes('onCommitted'));
  assert.ok(!(details.productEvents as string[]).includes('onBeforeNavigate'));
  assert.deepStrictEqual(
    (details.guardEvents as { host?: string; outcome?: string }[]).filter(
      (event) => event.host === host && String(event.outcome).includes('blocked')
    ),
    []
  );

  // The backstop: the next policy change closes it.
  disableGuard();
  await delay(7000);
  enableGuard();
  const screen = await waitTabBlocked(context, browser.testTabId, 25_000);
  details.screenAfterPolicyChange = screenSummary(screen);
  assert.strictEqual(screen.error, 'POLICY_BLOCKED');
  assert.strictEqual(screen.domain, host);
}

/**
 * For a product tree with the guard on one side only: everything behaves as
 * before the rule, with no held response and no refused request.
 */
export async function mixedVersion(context: Context, details: Details): Promise<void> {
  const { browser, hosts } = context;
  const capabilities = askNativeHost({ action: 'ping' }).capabilities as string[] | undefined;
  details.hostHasGuard = capabilities?.includes('navigation-policy') === true;
  details.extensionHasGuard = guardMentionsInXpi() > 0;
  details.hostSha256 = sha256(nativeHostFiles().binaryPath);
  assert.notStrictEqual(
    details.extensionHasGuard,
    details.hostHasGuard,
    'this case needs a product tree with the guard on exactly one side'
  );
  await withRecordingHost(async (recorded) => {
    await browser.freshTab();
    const mark = nativeLogSize();
    const id = `mixed-${token()}`;
    const url = eoUrl(hosts.main, 'page', { id });
    const startedAt = await startNavigation(context, url);
    const rendered = await poll(async () => (await beacons(id))[0], 'the page to run', 12_000);
    details.renderedAfterMs = rendered.at - startedAt;
    await delay(12_000);
    details.finalUrl = (await browser.tab(browser.testTabId)).url;
    details.blockedList = await browser.blockedDomains(browser.testTabId);
    details.pageScriptRuns = (await beacons(id)).length;
    details.guardEvents = guardDiagnostics(mark);
    const entries = recorded();
    details.hostRequests = [
      ...new Set(entries.filter((e) => e.direction === 'request').map((e) => e.action)),
    ];
    details.refused = entries.filter((e) => e.direction === 'refused');
    assert.ok(Number(details.renderedAfterMs) < 2000, 'the response was held');
    assert.strictEqual(details.finalUrl, url);
    assert.strictEqual(details.pageScriptRuns, 1);
    assert.ok(!JSON.stringify(details.blockedList).includes(hosts.main));
    assert.deepStrictEqual(
      (details.guardEvents as { tabId?: number }[]).filter(
        (event) => event.tabId === browser.testTabId
      ),
      []
    );
    assert.ok(entries.length > 0, 'the recording host saw no request');
    assert.ok(!(details.hostRequests as string[]).includes('get-navigation-policy'));
    assert.deepStrictEqual(details.refused, []);
  });
}

export async function studentReads(context: Context, details: Details): Promise<void> {
  const { student, hosts } = context;
  sh(`id ${STUDENT_USER} >/dev/null 2>&1 || useradd --create-home ${STUDENT_USER}`);
  const files = [PORTAL_MARKER, HEALTH_STATUS, PORTAL_DOMAINS_CONF, KILL_SWITCH];
  const verdicts: Details = {};
  details.studentVerdicts = verdicts;
  const access: Details = {};
  details.access = access;
  const asStudent = (command: string): boolean =>
    succeeds(`runuser -u ${STUDENT_USER} -- sh -c ${JSON.stringify(command)}`);

  const resume = pauseUnits([
    'captive-portal-detector.timer',
    'captive-portal-detector.service',
    'dnsmasq-watchdog.timer',
  ]);
  const undoDeclaration = declarePortalDomains([hosts.portal]);
  try {
    // Every file written by its real writer, as root.
    await student.forceLocalUpdate();
    writePortalMarker();
    sh('rm -f /var/lib/openpath/health-status; systemctl start dnsmasq-watchdog.service');
    await poll(() => fs.existsSync(HEALTH_STATUS), 'the watchdog to write health-status', 60_000);
    disableGuard();

    for (const file of files) {
      const dir = path.dirname(file);
      const before = fs.readFileSync(file, 'utf8');
      const checks = {
        stat: sh(`stat -c '%a %U:%G' ${file}`).trim(),
        directory: sh(`stat -c '%a %U:%G' ${dir}`).trim(),
        readable: asStudent(`cat ${file} >/dev/null`),
        append: asStudent(`echo x >> ${file}`),
        remove: asStudent(`rm -f ${file}`),
        replace: asStudent(`echo x > ${dir}/.eo-probe && mv ${dir}/.eo-probe ${file}`),
        unchanged: fs.existsSync(file) && fs.readFileSync(file, 'utf8') === before,
      };
      access[file] = checks;
      assert.strictEqual(checks.readable, true, `${file} is not readable by the student`);
      assert.strictEqual(checks.append, false, `${file} is writable`);
      assert.strictEqual(checks.remove, false, `${file} can be removed`);
      assert.strictEqual(checks.replace, false, `${file} can be replaced`);
      assert.strictEqual(checks.unchanged, true, `${file} changed`);
    }

    // One condition at a time, through the installed host run as the student.
    removePortalMarker();
    enableGuard();
    undoDeclaration();
    await student.forceLocalUpdate();
    clearFailOpenStatus();
    const ask = (host: string): boolean => embeddedOnlyVerdict(host, STUDENT_USER);
    verdicts.learned = ask(hosts.main);
    assert.strictEqual(verdicts.learned, true);
    disableGuard();
    verdicts.killSwitch = ask(hosts.main);
    enableGuard();
    writePortalMarker();
    verdicts.portalInProgress = ask(hosts.main);
    removePortalMarker();
    writeFailOpenStatus();
    verdicts.failOpen = ask(hosts.main);
    clearFailOpenStatus();
    verdicts.portalHostBeforeDeclaring = ask(hosts.portal);
    const undo = declarePortalDomains([hosts.portal]);
    try {
      await student.forceLocalUpdate();
      verdicts.declaredPortalHost = ask(hosts.portal);
    } finally {
      undo();
      await student.forceLocalUpdate();
    }
    assert.deepStrictEqual(verdicts, {
      learned: true,
      killSwitch: false,
      portalInProgress: false,
      failOpen: false,
      portalHostBeforeDeclaring: true,
      declaredPortalHost: false,
    });
  } finally {
    undoDeclaration();
    resume();
    sh(`userdel --remove ${STUDENT_USER}`, { allowFailure: true });
  }
}

export async function bootRestore(context: Context, details: Details): Promise<void> {
  const resume = pauseUnits(['dnsmasq-watchdog.timer', 'dnsmasq-watchdog.service']);
  try {
    writeFailOpenStatus();
    sh('systemctl restart openpath-firewall-restore.service');
    details.unit = sh(
      'systemctl show openpath-firewall-restore.service -p Result -p ExecMainStatus'
    ).trim();
    details.healthStatus = fs.existsSync(HEALTH_STATUS)
      ? fs.readFileSync(HEALTH_STATUS, 'utf8')
      : 'file removed';
    assert.ok(!String(details.healthStatus).includes('FAIL_OPEN'));
    await context.browser.freshTab();
  } finally {
    clearFailOpenStatus();
    resume();
  }
}
