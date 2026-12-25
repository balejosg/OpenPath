/**
 * Embedded-only navigation: a host known only because it was learned as a page
 * dependency keeps serving resources to allowed pages but does not open as a
 * top-level page.
 *
 * Every case is independent: it runs even if an earlier one failed, and the
 * phase fails at the end listing the failures. Results are written to
 * `embedded-only-navigation-cases.json` in the phase diagnostics directory.
 * `OPENPATH_EMBEDDED_ONLY_CASES` (comma separated ids) narrows a run.
 */
import assert from 'node:assert';
import { promises as dnsPromises } from 'node:dns';
import fs from 'node:fs';
import path from 'node:path';

import {
  Browser,
  clearFailOpenStatus,
  enableGuard,
  NATIVE_HOST_LOG,
  randomHost,
  removePortalMarker,
  sh,
  allowTestExtensions,
} from './embedded-only-navigation-support';
import type { StudentPolicyServerClient } from './student-policy-client';
import { StudentPolicyDriver } from './student-policy-driver';
import { optionalEnv } from './student-policy-env';
import type { StudentScenario } from './student-policy-types';
import {
  type LearnedHosts,
  type Context,
  NotCovered,
  type Details,
  type CaseBody,
  learnHosts,
  openOtherSite,
} from './embedded-only-navigation-context';
import {
  DOWNLOAD_DIR,
  provenance,
  guardPresent,
  resources,
  byUrl,
  byLink,
  byNewWindow,
  privateWindow,
  fromCache,
  byRedirect,
  documents,
  activeTypes,
  attachment,
  formPost,
  formPostNoContent,
  redirectHop,
  multipleChoices,
  revalidation,
  viewSource,
} from './embedded-only-navigation-cases-loads';
import {
  fileThenBack,
  approval,
  openTabs,
  backFromHistory,
  backAfterReconciliation,
  serviceWorker,
  supersededHold,
  learnedJustNow,
  lateVerdictOnPdf,
  popupVerify,
} from './embedded-only-navigation-cases-lifecycle';
import {
  portalDeclared,
  portalInProgress,
  failOpen,
  killSwitch,
  blockedSubdomainWins,
  blockedPathWins,
  allowedPathWins,
  hostStopped,
  hostSlow,
  subdomainDirect,
  subdomainByRedirect,
  subdomainRedirectLimit,
  mixedVersion,
  studentReads,
  bootRestore,
} from './embedded-only-navigation-cases-rules';
import {
  readerViewSpellings,
  NAVIGATION_OBSERVER_ID,
  readerViewAllowed,
  readerViewLearned,
  unknownContentType,
  replacedState,
  replacedStateThenBack,
  textThenServiceWorker,
  stalledPolicyQuery,
  beforeUnload,
  redirectBeforeNavigate,
} from './embedded-only-navigation-cases-content';
import { TIMING_PROBE_ID, performanceOverhead } from './embedded-only-navigation-cases-performance';

interface CaseResult {
  id: string;
  title: string;
  status: 'passed' | 'failed' | 'not-covered' | 'recorded';
  durationMs: number;
  details: Record<string, unknown>;
  error?: string;
}

const CASES: [id: string, title: string, body: CaseBody][] = [
  ['p00-provenance', 'what is installed and running', provenance],
  ['p01-guard-present', 'the host and extension under test know the rule', guardPresent],
  ['c01-resources', 'an allowed page loads resources and frames from a learned host', resources],
  ['c02-url', 'learned host opened by URL', byUrl],
  ['c02-link', 'learned host opened by a link', byLink],
  ['c02-new-window', 'learned host opened in a new window', byNewWindow],
  ['c02-private-window', 'learned host opened in a private window', privateWindow],
  ['c02-cache', 'learned host page served from the HTTP cache', fromCache],
  ['c02-redirect', 'an allowed site redirects to a learned host', byRedirect],
  ['c03-documents', 'PDF, image, text and JSON from a learned host open', documents],
  ['c04-active-types', 'SVG, RSS and XSL from a learned host are blocked', activeTypes],
  ['c05-attachment', 'an HTML attachment downloads', attachment],
  ['c06-post', 'a form POST arrives and its response page is blocked', formPost],
  ['c07-post-204', 'a form POST answered 204 leaves the tab', formPostNoContent],
  ['c08-redirect-hop', 'a 302 hop through a learned host reaches an allowed site', redirectHop],
  ['c09-300', 'a 300 with an HTML body is blocked', multipleChoices],
  ['c10-304', '304 revalidation: PDF opens, HTML is blocked', revalidation],
  ['c11-view-source', 'view-source of a learned page is blocked', viewSource],
  ['c12-approval', 'request, approval, page opens at the first attempt', approval],
  ['c12-popup-verify', 'the popup never calls an embedded-only host allowed', popupVerify],
  ['h-learned-just-now', 'a host learned seconds ago does not open', learnedJustNow],
  ['c13-open-tabs', 'open tabs when the policy becomes active', openTabs],
  ['c14-back', 'back to a learned page kept in history', backFromHistory],
  [
    'c14-back-after-reconcile',
    'back does not bounce after a tab is replaced',
    backAfterReconciliation,
  ],
  ['i-image-back', 'learned image, reload stopped, "back"', fileThenBack('image.png', 'reload')],
  ['i-text-back', 'learned text file, reload stopped, "back"', fileThenBack('text.txt', 'reload')],
  ['i-image-back-kept', 'learned image kept in history', fileThenBack('image.png', 'load')],
  ['i-text-back-kept', 'learned text file kept in history', fileThenBack('text.txt', 'load')],
  [
    'i-image-back-rewrites',
    'the same after 60 URL rewrites',
    fileThenBack('image.png', 'load', 60),
  ],
  ['i-text-back-rewrites', 'the same, text file', fileThenBack('text.txt', 'load', 60)],
  ['c15-service-worker', 'a page answered by a service worker is blocked', serviceWorker],
  ['c16-portal-declared', 'declared captive portal domain', portalDeclared],
  ['c16-portal-in-progress', 'captive portal in progress', portalInProgress],
  ['c16-fail-open', 'FAIL_OPEN health status', failOpen],
  ['c17-kill-switch', 'kill switch on, off, on with the same Firefox', killSwitch],
  ['c18-blocked-subdomain', 'a blocked subdomain keeps its reason', blockedSubdomainWins],
  ['c18-blocked-path', 'a blocked path keeps its reason', blockedPathWins],
  ['c18-allowed-path', 'an allowed-path rule does not open a learned host', allowedPathWins],
  ['c19-host-stopped', 'native host stopped', hostStopped],
  ['c19-host-slow', 'native host answering after 6 s, then history', hostSlow],
  ['c19-superseded', 'load again or leave while the response is held', supersededHold],
  ['c19-late-verdict-pdf', 'a PDF is never held nor replaced', lateVerdictOnPdf],
  ['c20-subdomain', 'subdomain of a learned host opened directly', subdomainDirect],
  [
    'c21-subdomain-redirect',
    'documented limit: a same-site redirect to a subdomain of a learned host stays open until the next policy change',
    subdomainRedirectLimit,
  ],
  [
    'c22-subdomain-redirect-cross-site',
    'another site redirects to a subdomain',
    (context, details) => subdomainByRedirect(context, details, openOtherSite),
  ],
  ['a-reader-view-allowed', 'Reader View of an allowed page keeps working', readerViewAllowed],
  ['a-reader-view-learned', 'Reader View of a learned page is blocked', readerViewLearned],
  ['a-reader-view-spellings', 'Reader View with other spellings', readerViewSpellings],
  ['b-unknown-content-type', 'x-unknown-content-type HTML is blocked', unknownContentType],
  ['c-replace-state', 'page that took the URL of a text file, policy turned on', replacedState],
  [
    'c-replace-state-back',
    '"back" to a page that took the URL of a text file',
    replacedStateThenBack,
  ],
  ['d-sw-after-text', 'service worker answers HTML for a URL seen as text', textThenServiceWorker],
  ['e-policy-query-stalled', 'policy query unanswered during a navigation', stalledPolicyQuery],
  ['f-beforeunload', 'learned page with a beforeunload handler (recorded)', beforeUnload],
  [
    'g-redirect-before-navigate',
    'onBeforeNavigate on a server redirect (recorded)',
    redirectBeforeNavigate,
  ],
  ['r-student-reads', 'the student reads the guard inputs and cannot change them', studentReads],
  ['r-boot-restore', 'boot restore clears a stale FAIL_OPEN', bootRestore],
  ['perf', 'time added to allowed navigations', performanceOverhead],
  ['m-mixed-version', 'guard on one side only: behaves as before the rule', mixedVersion],
];

// Observations of what Firefox does; a run of them is not a pass.
const RECORDED_ONLY = new Set(['f-beforeunload', 'g-redirect-before-navigate']);

// A case that could not run fails the phase unless it is listed here with the
// reason why that is acceptable. Nothing is, in this lane.
const ACCEPTED_NOT_COVERED = new Map<string, string>();

// Run only when named: they need a product tree with the guard on one side only.
const ON_REQUEST = new Set(['m-mixed-version']);

function resetState(): void {
  enableGuard();
  removePortalMarker();
  clearFailOpenStatus();
}

async function closeExtraWindows(browser: Browser): Promise<void> {
  const driver = browser.driver;
  const tabs = await browser.tabs();
  for (const tab of tabs) {
    if (tab.id !== browser.testTabId && !tab.url.startsWith('moz-extension://')) {
      await browser.admin(`await browser.tabs.remove(args[0]);`, tab.id);
    }
  }
  await driver
    .switchTo()
    .window(browser.testHandle)
    .catch(() => undefined);
}

async function resolution(host: string): Promise<string> {
  try {
    return (await dnsPromises.lookup(host)).address;
  } catch (error) {
    return String(error);
  }
}

/** What the agent holds about a learned host, for when it stops resolving. */
function learnedHostState(host: string): string {
  return sh(
    `cat /var/lib/openpath/runtime-dependency-overlay.json; echo; echo ---- dnsmasq; ` +
      `grep -rn '${host}' /etc/dnsmasq.d/; echo ---- log; tail -n 200 /var/log/openpath.log`,
    { allowFailure: true }
  );
}

export async function runEmbeddedOnlyNavigationScenarios(
  client: StudentPolicyServerClient,
  scenario: StudentScenario,
  diagnosticsDir: string
): Promise<void> {
  const selected = optionalEnv('OPENPATH_EMBEDDED_ONLY_CASES')?.split(',');
  const unknown = selected?.filter((id) => !CASES.some(([known]) => known === id)) ?? [];
  assert.deepStrictEqual(unknown, [], 'unknown case ids');

  const groupId = scenario.groups.restricted.id;
  const anchorHost = randomHost('anchor');
  const hosts: LearnedHosts = {
    main: randomHost('dep'),
    approval: randomHost('dep'),
    subdomainRule: randomHost('dep'),
    pathRule: randomHost('dep'),
    allowedPath: randomHost('dep'),
    portal: randomHost('dep'),
  };
  fs.mkdirSync(DOWNLOAD_DIR, { recursive: true });
  const student = new StudentPolicyDriver(scenario, {
    diagnosticsDir,
    preferences: {
      // Fixture hosts are plain http.
      'dom.serviceWorkers.testing.enabled': true,
      'browser.download.folderList': 2,
      'browser.download.dir': DOWNLOAD_DIR,
      'browser.download.useDownloadDir': true,
      'browser.download.always_ask_before_handling_new_types': false,
      'dom.disable_beforeunload': false,
    },
    // Reader View is opened from the browser's own UI.
    systemAccess: true,
    keepUserPrompts: true,
  });
  const results: CaseResult[] = [];
  const resultsPath = path.join(diagnosticsDir, 'embedded-only-navigation-cases.json');
  const save = (): void => {
    fs.writeFileSync(resultsPath, `${JSON.stringify({ anchorHost, hosts, results }, null, 2)}\n`);
  };

  try {
    await client.ensureWhitelistRule(groupId, anchorHost, 'embedded-only navigation anchor');
    const restorePolicies = allowTestExtensions([TIMING_PROBE_ID, NAVIGATION_OBSERVER_ID]);
    try {
      await student.setup();
    } finally {
      restorePolicies();
    }
    await student.forceLocalUpdate();
    await student.waitForDnsAddress(anchorHost);
    const browser = await Browser.open(student, anchorHost);
    const context: Context = { browser, client, student, scenario, groupId, hosts };
    await learnHosts(context);
    let learnedHostLost = false;

    for (const [id, title, body] of CASES) {
      if (selected ? !selected.includes(id) : ON_REQUEST.has(id)) {
        continue;
      }
      console.log(`SP-EMBEDDED-ONLY ${id}: ${title}`);
      const details: Details = {};
      const startedAt = Date.now();
      const result: CaseResult = { id, title, status: 'passed', durationMs: 0, details };
      try {
        await body(context, details);
        if (RECORDED_ONLY.has(id)) {
          result.status = 'recorded';
        }
      } catch (error) {
        result.status = error instanceof NotCovered ? 'not-covered' : 'failed';
        result.error = error instanceof Error ? error.message : String(error);
        if (result.status === 'failed') {
          await student.saveDiagnostics(`eo-${id}`).catch(() => undefined);
        }
      }
      result.durationMs = Date.now() - startedAt;
      // A case on a host that stopped resolving proves nothing about the rule.
      details.mainHostResolvesTo = await resolution(hosts.main);
      if (details.mainHostResolvesTo !== '127.0.0.1') {
        if (result.status === 'passed' || result.status === 'recorded') {
          result.status = 'failed';
          result.error = `${hosts.main} no longer resolves to the fixture server`;
        }
        if (!learnedHostLost) {
          learnedHostLost = true;
          fs.writeFileSync(
            path.join(diagnosticsDir, 'embedded-only-lost-host.txt'),
            `after ${id}\n${learnedHostState(hosts.main)}`
          );
        }
      }
      results.push(result);
      console.log(
        `SP-EMBEDDED-ONLY ${id}: ${result.status}${result.error ? ` - ${result.error}` : ''} ${JSON.stringify(details)}`
      );
      save();
      resetState();
      await closeExtraWindows(browser).catch((error: unknown) => {
        console.log(`SP-EMBEDDED-ONLY cleanup after ${id} failed: ${String(error)}`);
      });
    }
  } finally {
    resetState();
    if (fs.existsSync(NATIVE_HOST_LOG)) {
      fs.copyFileSync(NATIVE_HOST_LOG, path.join(diagnosticsDir, 'embedded-only-native-host.log'));
    }
    save();
    await student.teardown();
    await client.deleteGroupRuleByValue(groupId, 'whitelist', anchorHost).catch(() => undefined);
  }

  const failed = results.filter(
    (result) =>
      result.status === 'failed' ||
      (result.status === 'not-covered' && !ACCEPTED_NOT_COVERED.has(result.id))
  );
  assert.deepStrictEqual(
    failed.map((result) => result.id),
    [],
    `embedded-only navigation cases failed:\n${failed.map((result) => `${result.id}: ${String(result.error)}`).join('\n')}`
  );
}
