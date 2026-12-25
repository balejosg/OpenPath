/**
 * Embedded-only navigation. Time the extension adds to allowed navigations.
 */
import assert from 'node:assert';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { installFirefoxExtension } from './firefox-extension-install';
import {
  eoUrl,
  fixtureLog,
  guardDiagnostics,
  nativeLogSize,
  poll,
  token,
} from './embedded-only-navigation-support';
import { delay, getFixturePort } from './student-policy-env';
import {
  type Context,
  type Details,
  expectBlocked,
  withRecordingHost,
} from './embedded-only-navigation-context';

export const TIMING_PROBE_ID = 'nav-timing-probe@openpath.test';

const PERFORMANCE_SAMPLES = 120;

function writeTimingProbeExtension(): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'eo-timing-probe-'));
  const fixtureLogUrl = `http://127.0.0.1:${getFixturePort()}/eo/timing`;
  fs.writeFileSync(
    path.join(dir, 'manifest.json'),
    JSON.stringify({
      manifest_version: 2,
      name: 'navigation timing probe',
      version: '1.0',
      browser_specific_settings: { gecko: { id: TIMING_PROBE_ID } },
      permissions: ['webRequest', '<all_urls>'],
      background: { scripts: ['background.js'] },
    })
  );
  // Headers received -> response started: the span in which the guard holds.
  fs.writeFileSync(
    path.join(dir, 'background.js'),
    `const received = new Map();
const filter = { urls: ['<all_urls>'], types: ['main_frame'] };
browser.webRequest.onHeadersReceived.addListener((d) => {
  if (d.url.includes('probe=')) received.set(d.requestId, d.timeStamp);
}, filter);
browser.webRequest.onResponseStarted.addListener((d) => {
  const start = received.get(d.requestId);
  if (start === undefined) return;
  received.delete(d.requestId);
  const kind = d.url.includes('/eo/page') ? 'page' : 'document';
  const id = new URL(d.url).searchParams.get('probe');
  fetch('${fixtureLogUrl}?id=' + id + '&kind=' + kind + '&ms=' + (d.timeStamp - start));
}, filter);
`
  );
  return dir;
}

function percentile(values: number[], fraction: number): number {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.max(0, Math.ceil(fraction * sorted.length) - 1)] ?? Number.NaN;
}

/** The timings below mean nothing unless the guard is acting while they are taken. */
async function assertGuardBlocks(context: Context, when: string): Promise<void> {
  const { browser, hosts } = context;
  await browser.freshTab();
  const id = `perf-${when}-${token()}`;
  await browser.get(eoUrl(hosts.main, 'page', { id }));
  await expectBlocked(context, id, hosts.main);
}

export async function performanceOverhead(context: Context, details: Details): Promise<void> {
  const { browser } = context;
  await assertGuardBlocks(context, 'before');
  await installFirefoxExtension(browser.driver, writeTimingProbeExtension(), {
    permanent: false,
  });
  await delay(2000);
  await browser.freshTab();
  const run = `perf-${token()}`;
  const mark = nativeLogSize();
  for (let index = 0; index < PERFORMANCE_SAMPLES; index += 1) {
    await browser.get(eoUrl(browser.anchorHost, 'page', { id: `p${run}`, probe: run }));
    await browser.get(eoUrl(browser.anchorHost, 'text.txt', { id: `t${run}`, probe: run }));
  }
  const entries = await poll(
    async () => {
      const found = await fixtureLog(run);
      // `probe` also travels on the fixture requests; only timing reports count.
      const reports = found.filter((entry) => entry.path === '/eo/timing');
      return reports.length >= PERFORMANCE_SAMPLES * 2 ? reports : null;
    },
    'every timing report',
    20_000
  ).catch(async () => (await fixtureLog(run)).filter((entry) => entry.path === '/eo/timing'));

  const summarize = (kind: string): Details => {
    const values = entries
      .filter((entry) => entry.query.kind === kind)
      .map((entry) => Number(entry.query.ms));
    return {
      samples: values.length,
      p50: percentile(values, 0.5),
      p95: percentile(values, 0.95),
      max: Math.max(...values),
    };
  };
  details.allowedPage = summarize('page');
  details.textDocumentControl = summarize('document');
  // By tab: a late anchor event of an earlier case is not about these loads.
  details.guardEvents = guardDiagnostics(mark).filter(
    (event) => event.tabId === browser.testTabId && event.host === browser.anchorHost
  );
  const page = details.allowedPage as { samples: number; p95: number };
  assert.ok(page.samples >= 100, 'fewer than 100 samples');
  assert.ok(page.p95 < 100, `p95 ${String(page.p95)}ms is not under 100ms`);
  assert.deepStrictEqual(details.guardEvents, []);
  await assertGuardBlocks(context, 'after');
  // Outside the timed loop: allowed pages are among what the guard asks about.
  await withRecordingHost(async (recorded) => {
    await browser.freshTab();
    await delay(3000);
    const queried = recorded().filter(
      (e) => e.action === 'get-navigation-policy' && e.domains?.includes(browser.anchorHost)
    );
    details.anchorQueries = queried.length;
    assert.ok(queried.length > 0, 'the guard did not ask about the allowed page');
  });
}
