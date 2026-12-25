/**
 * Types and helpers shared by the embedded-only navigation cases.
 */
import assert from 'node:assert';
import { execFileSync } from 'node:child_process';
import { promises as dnsPromises } from 'node:dns';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import {
  beacons,
  BLOCK_REASON,
  Browser,
  documentRequests,
  embeddedOnlyVerdict,
  eoUrl,
  NATIVE_HOST_LOG,
  parseBlockedScreen,
  poll,
  recordedMessages,
  recordingHostScript,
  replaceNativeHost,
  slowHostScript,
  token,
  withContext,
  type BlockedScreen,
  type RecordedMessage,
} from './embedded-only-navigation-support';
import type { StudentPolicyServerClient } from './student-policy-client';
import { StudentPolicyDriver } from './student-policy-driver';
import { delay, optionalEnv } from './student-policy-env';
import type { StudentScenario } from './student-policy-types';

export const REPOSITORY_ROOT = path.resolve(__dirname, '../..');

export const SLOW_ANSWER_MS = 6000;

export interface LearnedHosts {
  main: string;
  approval: string;
  subdomainRule: string;
  pathRule: string;
  allowedPath: string;
  portal: string;
}

export interface Context {
  browser: Browser;
  client: StudentPolicyServerClient;
  student: StudentPolicyDriver;
  scenario: StudentScenario;
  groupId: string;
  hosts: LearnedHosts;
}

/** Thrown by a case that this lane cannot exercise. */
export class NotCovered extends Error {}

export type Details = Record<string, unknown>;

export type CaseBody = (context: Context, details: Details) => Promise<void>;

export function screenSummary(screen: BlockedScreen): Details {
  return { error: screen.error, domain: screen.domain, origin: screen.origin };
}

export async function expectBlocked(
  context: Context,
  id: string,
  host: string,
  options: { reason?: string; timeoutMs?: number; served?: boolean } = {}
): Promise<BlockedScreen> {
  let screen: BlockedScreen;
  try {
    screen = await context.browser.waitForBlocked(options.timeoutMs);
  } catch (error) {
    const rendered = (await beacons(id)).length;
    throw withContext(error, `page script ran ${String(rendered)} time(s)`);
  }
  await delay(1500);
  assert.strictEqual(screen.error, options.reason ?? BLOCK_REASON, `reason on ${screen.url}`);
  assert.strictEqual(screen.domain, host);
  assert.strictEqual((await beacons(id)).length, 0, `the page body of ${id} rendered`);
  if (options.served !== false) {
    assert.ok((await documentRequests(id)).length > 0, `the server never received ${id}`);
  }
  return screen;
}

/** The page ran its script and is still the one on screen a moment later. */
export async function expectOpened(context: Context, id: string, url: string): Promise<void> {
  await poll(
    async () => (await beacons(id)).length > 0,
    `the page script of ${id} (tab shows ${await context.browser.currentUrl()})`,
    12_000
  );
  await delay(2500);
  assert.strictEqual(await context.browser.currentUrl(), url);
}

/** Loads the test tab through `browser.tabs.update`, without waiting for it. */
export async function startNavigation(context: Context, url: string): Promise<number> {
  const startedAt = Date.now();
  await context.browser.navigateTab(context.browser.testTabId, url);
  return startedAt;
}

export async function waitTabBlocked(
  context: Context,
  tabId: number,
  timeoutMs: number,
  intervalMs = 100
): Promise<BlockedScreen> {
  let last = '';
  try {
    return await poll(
      async () => {
        last = (await context.browser.tab(tabId)).url;
        return parseBlockedScreen(last);
      },
      'the blocked screen in the tab',
      timeoutMs,
      intervalMs
    );
  } catch (error) {
    throw withContext(error, `the tab shows ${last}`);
  }
}

export async function learnHosts(context: Context): Promise<void> {
  const { student, browser, hosts } = context;
  const pending = Object.values(hosts) as string[];
  await browser.freshTab();
  const probe = async (host: string): Promise<'ok' | 'blocked'> =>
    student.runCrossOriginFetchProbe(eoUrl(host, 'ping'));
  for (const host of pending) {
    await probe(host);
  }
  await student.waitForConvergence(
    async () => {
      await student.forceLocalUpdate();
      for (const host of pending) {
        await student.assertDnsAllowed(host);
        assert.strictEqual(await probe(host), 'ok', `resources from ${host}`);
      }
    },
    { timeoutMs: 120_000, pollMs: 2000 }
  );
  for (const host of pending) {
    await student.assertWhitelistMissing(host);
  }
}

/** How often the guard of the packaged extension names the rule; 0 without a guard. */
export function guardMentionsInXpi(): number {
  return Number(
    execFileSync(
      'python3',
      [
        '-I',
        '-c',
        'import sys, zipfile\n' +
          'with zipfile.ZipFile(sys.argv[1]) as z:\n' +
          '  names = [n for n in z.namelist() if n.endswith("embedded-only-navigation-guard.js")]\n' +
          '  print(sum(z.read(n).count(b"EMBEDDED_ONLY") for n in names))',
        optionalEnv('OPENPATH_EXTENSION_PATH') ?? '',
      ],
      { encoding: 'utf8' }
    ).trim()
  );
}

export async function withGroupRule(
  context: Context,
  type: 'blocked_subdomain' | 'blocked_path' | 'allowed_path',
  value: string,
  refresh: () => Promise<void>,
  body: () => Promise<void>
): Promise<void> {
  const { client, student, groupId, browser } = context;
  await client.createGroupRule(groupId, type, value, 'embedded-only navigation precedence');
  try {
    await student.forceLocalUpdate();
    await browser.freshTab();
    await refresh();
    await delay(2000);
    await body();
  } finally {
    await client.deleteGroupRuleByValue(groupId, type, value);
    await student.forceLocalUpdate();
    await browser.freshTab();
    await refresh();
  }
}

/** Runs `body` with a host that answers the navigation policy `answerMs` late. */
export async function withSlowHost(answerMs: number, body: () => Promise<void>): Promise<void> {
  const restore = replaceNativeHost((real) => slowHostScript(real, answerMs));
  try {
    await delay(1000);
    await body();
  } finally {
    restore();
  }
}

export async function assertResolvesToFixture(host: string): Promise<void> {
  const addresses = await dnsPromises.lookup(host, { all: true });
  assert.ok(
    addresses.some((entry) => entry.address === '127.0.0.1'),
    `${host} does not resolve to the fixture server: ${JSON.stringify(addresses)}`
  );
}

/** An allowed page of another site, shown in a fresh tab. */
export async function openOtherSite(context: Context): Promise<string> {
  const { browser, client, student, groupId } = context;
  const host = `other-${token()}.127.0.0.1.nip.io`;
  await client.ensureWhitelistRule(groupId, host, 'embedded-only navigation second site');
  await student.forceLocalUpdate();
  await student.waitForDnsAddress(host);
  await browser.freshTab();
  const url = eoUrl(host, 'anchor', { id: `other-${token()}` });
  await browser.get(url);
  assert.strictEqual(await browser.currentUrl(), url);
  return host;
}

export async function watchBlock(
  context: Context,
  details: Details,
  url: string,
  id: string,
  timeoutMs: number
): Promise<BlockedScreen | null> {
  const startedAt = await startNavigation(context, url);
  let screen: BlockedScreen | null = null;
  let blockedAt = 0;
  try {
    screen = await waitTabBlocked(context, context.browser.testTabId, timeoutMs, 20);
    blockedAt = Date.now();
  } catch {
    // Recorded below: the page stayed.
  }
  await delay(1500);
  const rendered = await beacons(id);
  details.finalUrl = (await context.browser.tab(context.browser.testTabId)).url;
  details.screen = screen ? screenSummary(screen) : null;
  details.blockedAfterMs = screen ? blockedAt - startedAt : null;
  details.pageScriptRuns = rendered.length;
  details.serverRequests = (await documentRequests(id)).length;
  details.visibleMs = screen && rendered[0] ? Math.max(0, blockedAt - rendered[0].at) : null;
  return screen;
}

export function recordedVerdict(host: string): unknown {
  try {
    return embeddedOnlyVerdict(host);
  } catch (error) {
    return `unavailable: ${String(error).slice(0, 200)}`;
  }
}

/** Runs `body` with a pass-through host that notes what the browser asks of it. */
export async function withRecordingHost(
  body: (recorded: () => RecordedMessage[]) => Promise<void>
): Promise<void> {
  const file = path.join(os.tmpdir(), `eo-host-${token()}.jsonl`);
  const restore = replaceNativeHost((real) => recordingHostScript(real, file));
  try {
    // The extension connects again and re-reads what the host can do.
    await delay(8000);
    await body(() => recordedMessages(file));
  } finally {
    restore();
    fs.rmSync(file, { force: true });
  }
}

/** The product's own onBeforeNavigate/onCommitted records for one host. */
export function navigationDiagnostics(sinceBytes: number, host: string): string[] {
  return fs
    .readFileSync(NATIVE_HOST_LOG)
    .subarray(sinceBytes)
    .toString('utf8')
    .split('\n')
    .filter((line) => line.includes(`"host":"${host}:`) && line.includes('"kind":"navigation"'))
    .map((line) => /"source":"([^"]+)"/.exec(line)?.[1] ?? line);
}
