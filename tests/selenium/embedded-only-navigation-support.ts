/**
 * Browser and machine helpers of the embedded-only navigation scenarios. They
 * run inside the Linux student container as root, against the installed agent.
 */
import assert from 'node:assert';
import { execFileSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

import { By, type WebDriver } from 'selenium-webdriver';
import * as firefox from 'selenium-webdriver/firefox';

import type { StudentPolicyDriver } from './student-policy-driver';
import {
  buildFixtureUrl,
  buildHost,
  buildPopupUrl,
  delay,
  getFixturePort,
  optionalEnv,
} from './student-policy-env';

export const BLOCK_REASON = 'EMBEDDED_ONLY_NAVIGATION';
export const KILL_SWITCH = '/etc/openpath/embedded-only-navigation-guard.conf';
export const PORTAL_DOMAINS_CONF = '/etc/openpath/captive-portal-domains.conf';
export const PORTAL_MARKER = '/var/lib/openpath/captive-portal-active.state';
export const HEALTH_STATUS = '/var/lib/openpath/health-status';
export const OVERRIDES_CONF = '/etc/openpath/overrides.conf';
export const INSTALL_DIR = '/usr/local/lib/openpath';
export const NATIVE_HOST_LOG = '/root/.local/share/openpath/native-host.log';

const NATIVE_MANIFESTS = [
  '/root/.mozilla/native-messaging-hosts/whitelist_native_host.json',
  '/usr/lib/mozilla/native-messaging-hosts/whitelist_native_host.json',
];

export function token(): string {
  return randomBytes(4).toString('hex');
}

export function randomHost(label: string): string {
  return buildHost(`${label}-${token()}`);
}

export function eoUrl(host: string, path: string, query: Record<string, string> = {}): string {
  const search = new URLSearchParams(query).toString();
  return buildFixtureUrl(host, `/eo/${path}${search ? `?${search}` : ''}`);
}

export function sh(command: string, options: { allowFailure?: boolean } = {}): string {
  try {
    return execFileSync('bash', ['-c', command], {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
      timeout: 120_000,
      maxBuffer: 16 * 1024 * 1024,
    });
  } catch (error) {
    if (options.allowFailure) {
      return '';
    }
    throw error;
  }
}

export function succeeds(command: string): boolean {
  try {
    sh(command);
    return true;
  } catch {
    return false;
  }
}

export function sha256(filePath: string): string {
  return createHash('sha256').update(fs.readFileSync(filePath)).digest('hex');
}

// --- Fixture server log ---

export interface FixtureEntry {
  path: string;
  method: string;
  host: string;
  status: number;
  at: number;
  query: Record<string, string>;
  ifNoneMatch?: string;
  body: string;
}

export async function fixtureLog(id: string): Promise<FixtureEntry[]> {
  const response = await fetch(
    `http://127.0.0.1:${getFixturePort()}/eo/__log?id=${encodeURIComponent(id)}`
  );
  return (await response.json()) as FixtureEntry[];
}

export async function beacons(id: string): Promise<FixtureEntry[]> {
  return (await fixtureLog(id)).filter((entry) => entry.path === '/eo/beacon');
}

export async function documentRequests(id: string): Promise<FixtureEntry[]> {
  return (await fixtureLog(id)).filter((entry) => entry.path !== '/eo/beacon');
}

export async function poll<T>(
  read: () => Promise<T | null | undefined | false> | T | null | undefined | false,
  what: string,
  timeoutMs = 15_000,
  intervalMs = 100
): Promise<T> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const value = await read();
    if (value) {
      return value;
    }
    if (Date.now() >= deadline) {
      throw new Error(`Timed out after ${String(timeoutMs)}ms waiting for ${what}`);
    }
    await delay(intervalMs);
  }
}

// --- Browser session ---

export interface BlockedScreen {
  error: string;
  domain: string;
  origin: string | null;
  url: string;
}

/** The same error, saying what was on screen when it happened. */
export function withContext(error: unknown, context: string): Error {
  const failure = error instanceof Error ? error : new Error(String(error));
  failure.message = `${failure.message}; ${context}`;
  return failure;
}

export function parseBlockedScreen(url: string): BlockedScreen | null {
  if (!url.startsWith('moz-extension://') || !url.includes('/blocked/blocked.html')) {
    return null;
  }
  const parsed = new URL(url);
  return {
    error: parsed.searchParams.get('error') ?? '',
    domain: parsed.searchParams.get('domain') ?? '',
    origin: parsed.searchParams.get('origin'),
    url,
  };
}

export interface TabInfo {
  id: number;
  url: string;
  title: string;
  incognito: boolean;
  windowId: number;
}

/**
 * One Firefox with an extension page kept open to drive `browser.*` APIs, and a
 * test tab that is replaced for every case so no history leaks between them.
 */
export class Browser {
  private readonly adminHandle: string;

  public testHandle: string;

  public testTabId = -1;

  private constructor(
    public readonly student: StudentPolicyDriver,
    adminHandle: string,
    public readonly anchorHost: string
  ) {
    this.adminHandle = adminHandle;
    this.testHandle = adminHandle;
  }

  public static async open(student: StudentPolicyDriver, anchorHost: string): Promise<Browser> {
    const driver = student.getDriver();
    await driver.get(buildPopupUrl(student.getExtensionUuid()));
    return new Browser(student, await driver.getWindowHandle(), anchorHost);
  }

  public get driver(): WebDriver {
    return this.student.getDriver();
  }

  /** Runs `body` (an async function body) in the extension page. */
  public async admin<T>(body: string, ...args: unknown[]): Promise<T> {
    const driver = this.driver;
    const previous = await driver.getWindowHandle().catch(() => null);
    await driver.switchTo().window(this.adminHandle);
    try {
      const result = await driver.executeAsyncScript<{ value?: T; error?: string }>(
        `const done = arguments[arguments.length - 1];
         const args = Array.prototype.slice.call(arguments, 0, -1);
         (async (args) => { ${body} })(args).then(
           (value) => done({ value: value === undefined ? null : value }),
           (error) => done({ error: String(error) }));`,
        ...args
      );
      if (result.error !== undefined) {
        throw new Error(`Extension page script failed: ${result.error}`);
      }
      return result.value as T;
    } finally {
      if (previous !== null && previous !== this.adminHandle) {
        await driver
          .switchTo()
          .window(previous)
          .catch(() => undefined);
      }
    }
  }

  /** Runs `script` in Firefox's own window, on whatever tab is selected. */
  public async chrome<T>(script: string, ...args: unknown[]): Promise<T> {
    const driver = this.driver as firefox.Driver;
    await driver.setContext(firefox.Context.CHROME);
    try {
      return await driver.executeScript<T>(script, ...args);
    } finally {
      await driver.setContext(firefox.Context.CONTENT);
    }
  }

  public tabs(): Promise<TabInfo[]> {
    return this.admin<TabInfo[]>(
      `return (await browser.tabs.query({})).map((t) => ({
         id: t.id, url: t.url, title: t.title, incognito: t.incognito, windowId: t.windowId }));`
    );
  }

  public tab(tabId: number): Promise<TabInfo> {
    return this.admin<TabInfo>(
      `const t = await browser.tabs.get(args[0]);
       return { id: t.id, url: t.url, title: t.title, incognito: t.incognito, windowId: t.windowId };`,
      tabId
    );
  }

  public navigateTab(tabId: number, url: string): Promise<null> {
    return this.admin<null>(`await browser.tabs.update(args[0], { url: args[1] });`, tabId, url);
  }

  /** What the popup would list for the tab. */
  public blockedDomains(tabId: number): Promise<unknown> {
    return this.admin<unknown>(
      `return await browser.runtime.sendMessage({ action: 'getBlockedDomains', tabId: args[0] });`,
      tabId
    );
  }

  public anchorUrl(label = 'anchor'): string {
    return eoUrl(this.anchorHost, 'anchor', { id: label, n: token() });
  }

  /** Opens a new tab on an allowed page and drops the previous test tab. */
  public async freshTab(): Promise<string> {
    const driver = this.driver;
    const previousId = this.testTabId;
    await driver.switchTo().window(this.adminHandle);
    await driver.switchTo().newWindow('tab');
    this.testHandle = await driver.getWindowHandle();
    const url = this.anchorUrl();
    await driver.get(url);
    const tab = (await this.tabs()).find((candidate) => candidate.url === url);
    if (!tab) {
      throw new Error(`No tab shows ${url}`);
    }
    this.testTabId = tab.id;
    if (previousId >= 0) {
      await this.admin(`await browser.tabs.remove(args[0]).catch(() => undefined);`, previousId);
    }
    await driver.switchTo().window(this.testHandle);
    return url;
  }

  /** `driver.get` that tolerates a load event that never fires. */
  public async get(url: string): Promise<void> {
    try {
      await this.driver.get(url);
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      if (!/Navigation timed out|Reached error page/.test(message)) {
        throw error;
      }
    }
  }

  public currentUrl(): Promise<string> {
    return this.driver.getCurrentUrl();
  }

  public async waitForBlocked(timeoutMs = 15_000): Promise<BlockedScreen> {
    try {
      return await poll(
        async () => parseBlockedScreen(await this.currentUrl()),
        'the blocked screen',
        timeoutMs
      );
    } catch (error) {
      throw withContext(error, `the tab shows ${await this.currentUrl()}`);
    }
  }

  /** Adds a link or form to the current page and uses it like a user would. */
  public async clickLink(url: string, target?: '_blank'): Promise<void> {
    await this.driver.executeScript(
      `const a = document.createElement('a');
       a.id = 'eo-link'; a.href = arguments[0]; a.textContent = 'go';
       if (arguments[1]) a.target = arguments[1];
       document.body.appendChild(a);`,
      url,
      target ?? null
    );
    await this.driver.findElement(By.id('eo-link')).click();
  }

  public async submitForm(action: string, value: string): Promise<void> {
    await this.driver.executeScript(
      `window.__eoMarker = 'same document';
       const form = document.createElement('form');
       form.method = 'POST'; form.action = arguments[0];
       const input = document.createElement('input');
       input.type = 'hidden'; input.name = 'field'; input.value = arguments[1];
       const button = document.createElement('button');
       button.id = 'eo-submit'; button.type = 'submit'; button.textContent = 'send';
       form.append(input, button);
       document.body.appendChild(form);`,
      action,
      value
    );
    await this.driver.findElement(By.id('eo-submit')).click();
  }
}

// --- Native host ---

export interface NativeHostFiles {
  manifestPath: string;
  binaryPath: string;
}

export function nativeHostFiles(): NativeHostFiles {
  const manifestPath = NATIVE_MANIFESTS.find((candidate) => fs.existsSync(candidate));
  if (!manifestPath) {
    throw new Error('Native messaging manifest not found');
  }
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8')) as { path: string };
  return { manifestPath, binaryPath: fs.realpathSync(manifest.path) };
}

function killNativeHosts(): void {
  // Firefox may start the host through a symlink, so match on the name. The
  // bracket keeps the shell running pkill out of its own match.
  sh(`pkill -f '[o]penpath-native-host'`, { allowFailure: true });
}

/** Puts `script` where Firefox starts the host; returns how to undo it. */
export function replaceNativeHost(script: (realBinary: string) => string): () => void {
  const { binaryPath } = nativeHostFiles();
  const realBinary = `${binaryPath}.eo-real`;
  fs.renameSync(binaryPath, realBinary);
  fs.writeFileSync(binaryPath, script(realBinary), { mode: 0o755 });
  killNativeHosts();
  return () => {
    fs.renameSync(realBinary, binaryPath);
    killNativeHosts();
  };
}

// The agent runs the same binary to read and write its learned dependencies.
// The replacements break only the browser's side of it, or an agent update
// running meanwhile would drop every learned host from DNS.
const AGENT_SUBCOMMAND = 'runtime-dependency-overlay';

function passAgentCommands(realBinary: string): string {
  return `if (process.argv[2] === ${JSON.stringify(AGENT_SUBCOMMAND)}) {
  const run = require('node:child_process').spawnSync(${JSON.stringify(realBinary)}, process.argv.slice(2), { stdio: 'inherit' });
  process.exit(run.status ?? 1);
}`;
}

export function stoppedHostScript(realBinary: string): string {
  return `#!/bin/sh\n[ "$1" = ${AGENT_SUBCOMMAND} ] && exec '${realBinary}' "$@"\nexit 1\n`;
}

/** A host that holds back only the navigation policy answers. */
export function slowHostScript(realBinary: string, delayMs: number): string {
  return `#!${process.execPath}
${passAgentCommands(realBinary)}
const { spawn } = require('node:child_process');
const child = spawn(${JSON.stringify(realBinary)}, process.argv.slice(2), { stdio: ['pipe', 'pipe', 'inherit'] });
process.stdin.pipe(child.stdin);
let buffered = Buffer.alloc(0);
let held = 0;
let childDone = false;
const finish = () => { if (childDone && held === 0) process.stdout.write('', () => process.exit(0)); };
child.stdout.on('data', (chunk) => {
  buffered = Buffer.concat([buffered, chunk]);
  while (buffered.length >= 4 && buffered.length >= 4 + buffered.readUInt32LE(0)) {
    const frame = buffered.subarray(0, 4 + buffered.readUInt32LE(0));
    buffered = buffered.subarray(frame.length);
    let action = '';
    try { action = JSON.parse(frame.subarray(4).toString('utf8')).action; } catch {}
    if (action === 'get-navigation-policy') {
      held += 1;
      setTimeout(() => { process.stdout.write(frame); held -= 1; finish(); }, ${String(delayMs)});
    } else {
      process.stdout.write(frame);
    }
  }
});
child.on('close', () => { childDone = true; finish(); });
process.stdout.on('error', () => process.exit(0));
`;
}

const FIREFOX_POLICY_FILES = [
  '/etc/firefox/policies/policies.json',
  '/etc/firefox-esr/policies/policies.json',
  '/usr/lib/firefox-esr/distribution/policies.json',
  '/usr/lib/firefox/distribution/policies.json',
  '/opt/firefox/distribution/policies.json',
];

/**
 * The managed browser refuses every other add-on. This allows the lane's own
 * observers by id, in its container, for a Firefox started before `restore`.
 */
export function allowTestExtensions(ids: string[]): () => void {
  const binary = optionalEnv('OPENPATH_FIREFOX_BINARY');
  const files = binary
    ? [...FIREFOX_POLICY_FILES, path.join(path.dirname(binary), 'distribution/policies.json')]
    : FIREFOX_POLICY_FILES;
  const originals = new Map<string, string>();
  for (const file of new Set(files)) {
    if (!fs.existsSync(file)) {
      continue;
    }
    const text = fs.readFileSync(file, 'utf8');
    const parsed = JSON.parse(text) as {
      policies?: { ExtensionSettings?: Record<string, unknown> };
    };
    const settings = parsed.policies?.ExtensionSettings;
    if (!settings) {
      continue;
    }
    originals.set(file, text);
    for (const id of ids) {
      settings[id] = { installation_mode: 'allowed' };
    }
    fs.writeFileSync(file, JSON.stringify(parsed, null, 2));
  }
  assert.ok(originals.size > 0, 'no Firefox policy file blocks add-ons');
  return () => {
    originals.forEach((text, file) => {
      fs.writeFileSync(file, text);
    });
  };
}

/** A host that stops answering anything while `flagFile` exists. */
export function stallingHostScript(realBinary: string, flagFile: string): string {
  return `#!${process.execPath}
${passAgentCommands(realBinary)}
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const child = spawn(${JSON.stringify(realBinary)}, process.argv.slice(2), { stdio: ['pipe', 'pipe', 'inherit'] });
process.stdin.pipe(child.stdin);
let buffered = Buffer.alloc(0);
child.stdout.on('data', (chunk) => {
  buffered = Buffer.concat([buffered, chunk]);
  while (buffered.length >= 4 && buffered.length >= 4 + buffered.readUInt32LE(0)) {
    const frame = buffered.subarray(0, 4 + buffered.readUInt32LE(0));
    buffered = buffered.subarray(frame.length);
    if (!fs.existsSync(${JSON.stringify(flagFile)})) process.stdout.write(frame);
  }
});
child.on('close', () => process.stdout.write('', () => process.exit(0)));
process.stdout.on('error', () => process.exit(0));
`;
}

export interface RecordedMessage {
  direction: 'request' | 'refused';
  action?: string;
  domains?: string[];
  error?: string;
}

/** A pass-through host that notes each browser request and each refused answer. */
export function recordingHostScript(realBinary: string, logFile: string): string {
  return `#!${process.execPath}
${passAgentCommands(realBinary)}
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const child = spawn(${JSON.stringify(realBinary)}, process.argv.slice(2), { stdio: ['pipe', 'pipe', 'inherit'] });
const note = (entry) => fs.appendFileSync(${JSON.stringify(logFile)}, JSON.stringify(entry) + '\\n');
function frames(onFrame) {
  let buffered = Buffer.alloc(0);
  return (chunk) => {
    buffered = Buffer.concat([buffered, chunk]);
    while (buffered.length >= 4 && buffered.length >= 4 + buffered.readUInt32LE(0)) {
      const frame = buffered.subarray(0, 4 + buffered.readUInt32LE(0));
      buffered = buffered.subarray(frame.length);
      let message = {};
      try { message = JSON.parse(frame.subarray(4).toString('utf8')); } catch {}
      onFrame(frame, message);
    }
  };
}
process.stdin.on('data', frames((frame, message) => {
  note({ direction: 'request', action: message.action, domains: message.domains });
  child.stdin.write(frame);
}));
process.stdin.on('end', () => child.stdin.end());
child.stdout.on('data', frames((frame, message) => {
  if (message.success === false) {
    note({ direction: 'refused', action: message.action, error: message.error });
  }
  process.stdout.write(frame);
}));
child.on('close', () => process.stdout.write('', () => process.exit(0)));
process.stdout.on('error', () => process.exit(0));
`;
}

export function recordedMessages(logFile: string): RecordedMessage[] {
  if (!fs.existsSync(logFile)) {
    return [];
  }
  return fs
    .readFileSync(logFile, 'utf8')
    .split('\n')
    .filter(Boolean)
    .map((line) => JSON.parse(line) as RecordedMessage);
}

/** One framed request to the installed host, as `user` (root when omitted). */
export function askNativeHost(
  message: Record<string, unknown>,
  user?: string
): Record<string, unknown> {
  const { binaryPath, manifestPath } = nativeHostFiles();
  const payload = Buffer.from(JSON.stringify(message), 'utf8');
  const header = Buffer.alloc(4);
  header.writeUInt32LE(payload.length, 0);
  const command = user
    ? ['runuser', '-u', user, '--', 'env', `HOME=/home/${user}`, binaryPath]
    : [binaryPath];
  const [file = binaryPath, ...args] = command;
  const output = execFileSync(file, [...args, manifestPath, 'openpath-block-monitor@openpath'], {
    input: Buffer.concat([header, payload]),
    timeout: 30_000,
    cwd: '/',
  });
  const length = output.readUInt32LE(0);
  return JSON.parse(output.subarray(4, 4 + length).toString('utf8')) as Record<string, unknown>;
}

export function embeddedOnlyVerdict(host: string, user?: string): boolean {
  const response = askNativeHost({ action: 'get-navigation-policy', domains: [host] }, user);
  const results = response.results as { embedded_only: boolean }[] | undefined;
  if (response.success !== true || !results?.[0]) {
    throw new Error(`Unexpected native host answer: ${JSON.stringify(response)}`);
  }
  return results[0].embedded_only;
}

export function guardDiagnostics(sinceBytes = 0): Record<string, unknown>[] {
  if (!fs.existsSync(NATIVE_HOST_LOG)) {
    return [];
  }
  return fs
    .readFileSync(NATIVE_HOST_LOG)
    .subarray(sinceBytes)
    .toString('utf8')
    .split('\n')
    .filter((line) => line.includes('navigation-guard'))
    .map((line) => {
      const json = line.slice(line.indexOf('{'));
      try {
        return JSON.parse(json) as Record<string, unknown>;
      } catch {
        return { raw: line };
      }
    });
}

export function nativeLogSize(): number {
  return fs.existsSync(NATIVE_HOST_LOG) ? fs.statSync(NATIVE_HOST_LOG).size : 0;
}

// --- Agent state ---

export function disableGuard(): void {
  fs.writeFileSync(KILL_SWITCH, 'disabled\n', { mode: 0o644 });
}

export function enableGuard(): void {
  fs.rmSync(KILL_SWITCH, { force: true });
}

export function writeFailOpenStatus(): void {
  fs.writeFileSync(
    HEALTH_STATUS,
    `${JSON.stringify({ timestamp: new Date().toISOString(), status: 'FAIL_OPEN', fail_count: 3 }, null, 4)}\n`,
    { mode: 0o644 }
  );
}

export function clearFailOpenStatus(): void {
  if (
    fs.existsSync(HEALTH_STATUS) &&
    fs.readFileSync(HEALTH_STATUS, 'utf8').includes('FAIL_OPEN')
  ) {
    fs.rmSync(HEALTH_STATUS, { force: true });
  }
}

/** Writes the marker with the agent's own function, as the detector does. */
export function writePortalMarker(): string {
  sh(`export INSTALL_DIR=${INSTALL_DIR}
      for lib in common dns firewall captive-portal; do source "$INSTALL_DIR/lib/$lib.sh"; done
      write_portal_mode_marker "$(date +%s)"`);
  return fs.readFileSync(PORTAL_MARKER, 'utf8');
}

export function removePortalMarker(): void {
  fs.rmSync(PORTAL_MARKER, { force: true });
}

/** Stops the units that are active and returns how to start them again. */
export function pauseUnits(units: string[]): () => void {
  // A oneshot service in the middle of a run is "activating", not "active".
  const active = units.filter((unit) =>
    succeeds(`systemctl show -p ActiveState --value ${unit} | grep -qE '^(active|activating)$'`)
  );
  for (const unit of active) {
    sh(`systemctl stop ${unit}`);
  }
  return () => {
    for (const unit of active) {
      sh(`systemctl start ${unit}`, { allowFailure: true });
    }
  };
}

/** Declares portal domains the way an administrator does; returns the undo. */
export function declarePortalDomains(hosts: string[]): () => void {
  const previous = fs.existsSync(OVERRIDES_CONF) ? fs.readFileSync(OVERRIDES_CONF) : null;
  fs.appendFileSync(
    OVERRIDES_CONF,
    `\nOPENPATH_CAPTIVE_PORTAL_SPLIT_DNS_HOSTS='${hosts.join(',')}'\n`
  );
  return () => {
    if (previous === null) {
      fs.rmSync(OVERRIDES_CONF, { force: true });
    } else {
      fs.writeFileSync(OVERRIDES_CONF, previous);
    }
  };
}
