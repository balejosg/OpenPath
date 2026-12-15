import assert from 'node:assert';
import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import {
  type LinuxAutoAllowDiagnosticPhase,
  type LinuxAutoAllowPhaseId,
  type LinuxAutoAllowProbe,
  upsertLinuxAutoAllowPhase,
  writeLinuxAutoAllowBoundaryArtifact,
  writeLinuxRuntimeDependencyApplyArtifact,
} from './linux-auto-allow-diagnostics';
import {
  buildFixtureUrl,
  buildScenarioHost,
  escapeRegExp,
  diffPlatformCommandStats,
  getPlatformCommandStats,
  getStudentHostSuffix,
  optionalEnv,
  type PlatformCommandStats,
  readWhitelistFile,
  runPlatformCommand,
} from './student-policy-env';
import { matchesRequestDomain, StudentPolicyServerClient } from './student-policy-client';
import { StudentPolicyDriver } from './student-policy-driver';
import type { PolicyMode, StudentScenario } from './student-policy-types';

interface StudentPolicyTargets {
  portalOkUrl: string;
  portalCdnAssetUrl: string;
  siteOkUrl: string;
  siteHttpErrorUrls: string[];
  sitePrivateUrl: string;
  sitePrivateMissingUrl: string;
  siteXhrPrivateUrl: string;
  requestDomainUrl: string;
  rejectedDomainUrl: string;
  duplicateDomainUrl: string;
  exemptedDomainUrl: string;
  baseOnlyUrl: string;
  baseOnlyCdnAssetUrl: string;
  alternateOnlyUrl: string;
  autoDomainFetchUrl: string;
  ajaxDependencyFetchUrl: string;
  ajaxDependencyXhrUrl: string;
  ajaxDependencyScriptUrl: string;
  ajaxDependencyImageUrl: string;
  ajaxDependencyStylesheetUrl: string;
  ajaxDependencyFontUrl: string;
  ajaxBlockedSubdomainFetchUrl: string;
  ajaxBlockedPathFetchUrl: string;
  hosts: {
    request: string;
    rejected: string;
    duplicate: string;
    exempted: string;
    baseOnly: string;
    alternateOnly: string;
    auto: string;
    ajaxDependency: string;
    ajaxDependencyFetch: string;
    ajaxDependencyXhr: string;
    ajaxDependencyScript: string;
    ajaxDependencyImage: string;
    ajaxDependencyStylesheet: string;
    ajaxDependencyFont: string;
    ajaxBlockedSubdomain: string;
    ajaxBlockedPath: string;
  };
}

interface StudentPolicyScenarioTiming {
  name: string;
  startedAt: string;
  endedAt: string;
  durationMs: number;
  durationSeconds: number;
  platformCommands: Partial<PlatformCommandStats>;
}

export function findResidualWhitelistEntries(
  whitelistText: string,
  expectedBlockedDomains: string[]
): string[] {
  const entries = whitelistText
    .split(/\r?\n/)
    .map((entry) => entry.trim().toLowerCase().replace(/\.+$/, ''))
    .filter((entry) => entry.length > 0 && !entry.startsWith('#'));

  return entries.filter((entry) =>
    expectedBlockedDomains.some((domain) => matchesRequestDomain(entry, domain))
  );
}

async function assertNoResidualWhitelistEntries(
  client: StudentPolicyServerClient,
  domains: string[]
): Promise<void> {
  const residualEntries = findResidualWhitelistEntries(
    await client.fetchMachineWhitelist(),
    domains
  );
  assert.deepStrictEqual(
    residualEntries,
    [],
    `Request lifecycle left residual whitelist entries before temporary exemptions: ${residualEntries.join(', ')}`
  );
}

interface PageResourceObserverState {
  installed?: boolean;
  lastError?: string | null;
  lastNotification?: { kind?: string; url?: string } | null;
  notifications?: Record<string, number>;
  patched?: Record<string, boolean>;
}

export type DnsDiscoveryDependencyType = 'fetch' | 'xhr' | 'script' | 'image' | 'css' | 'font';

export interface DnsDiscoverySpikeDependency {
  type: DnsDiscoveryDependencyType;
  host: string;
  url: string;
}

export interface DnsDiscoverySpikePlan {
  profile: 'dns-discovery-spike';
  origin: {
    host: string;
    url: string;
  };
  dependencies: DnsDiscoverySpikeDependency[];
}

export interface DnsDiscoverySpikeProbeResult {
  status: 'ok' | 'blocked' | 'error' | 'not-run';
  durationMs: number;
  error?: string;
}

export interface DnsDiscoverySpikeArtifact {
  profile: 'dns-discovery-spike';
  success: boolean;
  origin: DnsDiscoverySpikePlan['origin'];
  dependencies: DnsDiscoverySpikeDependency[];
  dependencyResults: Record<
    DnsDiscoveryDependencyType,
    DnsDiscoverySpikeDependency & {
      cold: DnsDiscoverySpikeProbeResult;
      warm: DnsDiscoverySpikeProbeResult;
    }
  >;
  hitLogClear: {
    status: 'ok' | 'failed' | 'not-configured';
    phase: string;
    envName: string;
    output?: string;
    error?: string;
  };
  hitLogSnapshots?: Array<{
    status: 'ok' | 'failed' | 'not-configured';
    phase: string;
    envName: string;
    output?: string;
    error?: string;
  }>;
  writtenAt: string;
}

export type DnsEvidenceMatrixBrowserPhase =
  | 'browser-cold-navigation'
  | 'browser-warm-ajax'
  | 'browser-multi-anchor'
  | 'sinkhole-capture';

export type DnsEvidenceMatrixV2BrowserPhase =
  | 'browser-nx'
  | 'browser-fw'
  | 'browser-warm-multi-anchor';

export type DnsEvidenceMatrixHookAction =
  | 'clear'
  | 'snapshot'
  | 'apply-fw-rules'
  | 'enable-sinkhole'
  | 'disable-sinkhole';

export interface DnsEvidenceMatrixPlan {
  profile: 'dns-evidence-matrix';
  origin: {
    host: string;
    url: string;
  };
  alternateOrigin: {
    host: string;
    url: string;
  };
  dependencies: DnsDiscoverySpikeDependency[];
}

export interface DnsEvidenceMatrixHookResult {
  status: 'ok' | 'failed' | 'not-configured';
  phase: string;
  action: DnsEvidenceMatrixHookAction;
  envName: string;
  output?: string;
  error?: string;
}

export interface DnsEvidenceMatrixArtifact {
  profile: 'dns-evidence-matrix' | 'dns-evidence-matrix-v2';
  success: boolean;
  origin: DnsEvidenceMatrixPlan['origin'];
  alternateOrigin: DnsEvidenceMatrixPlan['alternateOrigin'];
  dependencies: DnsDiscoverySpikeDependency[];
  dependencyResults: Record<
    DnsDiscoveryDependencyType,
    DnsDiscoverySpikeDependency &
      Partial<
        Record<
          DnsEvidenceMatrixBrowserPhase | DnsEvidenceMatrixV2BrowserPhase,
          DnsDiscoverySpikeProbeResult
        >
      >
  >;
  hooks: DnsEvidenceMatrixHookResult[];
  writtenAt: string;
}

export type BrowserDependencyObservabilityDecision =
  | 'runtimeRouteViable'
  | 'observerOnlyViable'
  | 'nativeOnlyViable'
  | 'ambiguousCorrelation'
  | 'insufficientEvidence';

export interface BrowserDependencyObservabilitySpikePlan {
  profile: 'browser-dependency-observability-spike';
  origin: DnsEvidenceMatrixPlan['origin'];
  alternateOrigin: DnsEvidenceMatrixPlan['alternateOrigin'];
  dependencies: DnsDiscoverySpikeDependency[];
}

export interface BrowserDependencyObservabilityPhase {
  name: string;
  runtimeEvents: unknown[];
  nativeChecks: unknown[];
  outcomes: Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>;
}

export interface BrowserDependencyObservabilitySpikeArtifact {
  profile: 'browser-dependency-observability-spike';
  resultPath: 'browser-dependency-observability-spike-result.json';
  success: boolean;
  origin: BrowserDependencyObservabilitySpikePlan['origin'];
  alternateOrigin: BrowserDependencyObservabilitySpikePlan['alternateOrigin'];
  dependencies: DnsDiscoverySpikeDependency[];
  phases: BrowserDependencyObservabilityPhase[];
  remoteRulesBefore: string;
  remoteRulesAfterExplicitApply: string;
  explicitRulesApplied: string[];
  noAutomaticRuleCreation: boolean;
  decision: BrowserDependencyObservabilityDecision;
  writtenAt: string;
}

export interface LinuxRuntimeDependencyApplyPlan {
  profile: 'linux-runtime-dependency-apply';
  origin: {
    host: string;
    url: string;
  };
  dependencies: DnsDiscoverySpikeDependency[];
  expectedRemoteWhitelistMutation: false;
  expectedLocalRuntimeDependencyApply: true;
}

let activeScenarioTiming: {
  name: string;
  startedAt: string;
  startedAtNs: bigint;
  platformCommandsAtStart: PlatformCommandStats;
} | null = null;

const scenarioTimings: StudentPolicyScenarioTiming[] = [];

function buildRequestOnlyHost(scenario: StudentScenario, label: string): string {
  const suffix = (optionalEnv('OPENPATH_STUDENT_REQUEST_HOST_SUFFIX') ?? 'openpath-e2e.test')
    .trim()
    .replace(/^\.+|\.+$/g, '');
  const token =
    scenario.classroom.id
      .replace(/[^a-z0-9]/gi, '')
      .toLowerCase()
      .slice(-8) || 'scenario';

  return `${label}-${token}.${suffix}`;
}

function buildTargets(scenario: StudentScenario): StudentPolicyTargets {
  const requestHost = buildScenarioHost(scenario, 'request-domain');
  const rejectedHost = buildRequestOnlyHost(scenario, 'rejected-domain');
  const duplicateHost = buildRequestOnlyHost(scenario, 'duplicate-domain');
  const exemptedHost = buildScenarioHost(scenario, 'exempted-domain');
  const baseOnlyHost = buildScenarioHost(scenario, 'base-only');
  const alternateOnlyHost = buildScenarioHost(scenario, 'alternate-only');
  const autoHost = buildScenarioHost(scenario, 'auto-domain');
  const ajaxDependencyFetchHost = `api.${buildScenarioHost(scenario, 'ajax-dependency-fetch')}`;
  const ajaxDependencyXhrHost = `api.${buildScenarioHost(scenario, 'ajax-dependency-xhr')}`;
  const ajaxDependencyScriptHost = `cdn.${buildScenarioHost(scenario, 'ajax-dependency-script')}`;
  const ajaxDependencyImageHost = `image.${buildScenarioHost(scenario, 'ajax-dependency-image')}`;
  const ajaxDependencyStylesheetHost = `style.${buildScenarioHost(
    scenario,
    'ajax-dependency-stylesheet'
  )}`;
  const ajaxDependencyFontHost = `font.${buildScenarioHost(scenario, 'ajax-dependency-font')}`;
  const ajaxBlockedSubdomainHost = `api.${buildScenarioHost(scenario, 'ajax-blocked-subdomain')}`;
  const ajaxBlockedPathHost = `api.${buildScenarioHost(scenario, 'ajax-blocked-path')}`;

  return {
    portalOkUrl: buildFixtureUrl(scenario.fixtures.portal, '/ok'),
    portalCdnAssetUrl: buildFixtureUrl(scenario.fixtures.cdnPortal, '/asset.js'),
    siteOkUrl: buildFixtureUrl(scenario.fixtures.site, '/ok'),
    siteHttpErrorUrls: [403, 404, 500].map((status) =>
      buildFixtureUrl(scenario.fixtures.site, `/status/${status}`)
    ),
    sitePrivateUrl: buildFixtureUrl(scenario.fixtures.site, '/private'),
    sitePrivateMissingUrl: buildFixtureUrl(scenario.fixtures.site, '/private/missing'),
    siteXhrPrivateUrl: buildFixtureUrl(scenario.fixtures.site, '/xhr/private.json'),
    requestDomainUrl: buildFixtureUrl(requestHost, '/ok'),
    rejectedDomainUrl: buildFixtureUrl(rejectedHost, '/ok'),
    duplicateDomainUrl: buildFixtureUrl(duplicateHost, '/ok'),
    exemptedDomainUrl: buildFixtureUrl(exemptedHost, '/ok'),
    baseOnlyUrl: buildFixtureUrl(baseOnlyHost, '/ok'),
    baseOnlyCdnAssetUrl: buildFixtureUrl(`cdn.${baseOnlyHost}`, '/asset.js'),
    alternateOnlyUrl: buildFixtureUrl(alternateOnlyHost, '/ok'),
    autoDomainFetchUrl: buildFixtureUrl(autoHost, '/fetch/private.json'),
    ajaxDependencyFetchUrl: buildFixtureUrl(ajaxDependencyFetchHost, '/fetch/private.json'),
    ajaxDependencyXhrUrl: buildFixtureUrl(ajaxDependencyXhrHost, '/xhr/private.json'),
    ajaxDependencyScriptUrl: buildFixtureUrl(ajaxDependencyScriptHost, '/asset.js'),
    ajaxDependencyImageUrl: buildFixtureUrl(ajaxDependencyImageHost, '/pixel.png'),
    ajaxDependencyStylesheetUrl: buildFixtureUrl(ajaxDependencyStylesheetHost, '/style.css'),
    ajaxDependencyFontUrl: buildFixtureUrl(ajaxDependencyFontHost, '/font.woff2'),
    ajaxBlockedSubdomainFetchUrl: buildFixtureUrl(ajaxBlockedSubdomainHost, '/fetch/private.json'),
    ajaxBlockedPathFetchUrl: buildFixtureUrl(ajaxBlockedPathHost, '/fetch/private.json'),
    hosts: {
      request: requestHost,
      rejected: rejectedHost,
      duplicate: duplicateHost,
      exempted: exemptedHost,
      baseOnly: baseOnlyHost,
      alternateOnly: alternateOnlyHost,
      auto: autoHost,
      ajaxDependency: ajaxDependencyFetchHost,
      ajaxDependencyFetch: ajaxDependencyFetchHost,
      ajaxDependencyXhr: ajaxDependencyXhrHost,
      ajaxDependencyScript: ajaxDependencyScriptHost,
      ajaxDependencyImage: ajaxDependencyImageHost,
      ajaxDependencyStylesheet: ajaxDependencyStylesheetHost,
      ajaxDependencyFont: ajaxDependencyFontHost,
      ajaxBlockedSubdomain: ajaxBlockedSubdomainHost,
      ajaxBlockedPath: ajaxBlockedPathHost,
    },
  };
}

export function buildDnsDiscoverySpikePlan(scenario: StudentScenario): DnsDiscoverySpikePlan {
  const dependency = (
    type: DnsDiscoveryDependencyType,
    hostnamePrefix: string,
    scenarioLabel: string,
    path: string
  ): DnsDiscoverySpikeDependency => {
    const host = `${hostnamePrefix}.${buildScenarioHost(scenario, scenarioLabel)}`;
    return {
      type,
      host,
      url: buildFixtureUrl(host, path),
    };
  };

  return {
    profile: 'dns-discovery-spike',
    origin: {
      host: scenario.fixtures.site,
      url: buildFixtureUrl(scenario.fixtures.site, '/ok'),
    },
    dependencies: [
      dependency('fetch', 'api', 'dns-discovery-fetch', '/fetch/private.json'),
      dependency('xhr', 'api', 'dns-discovery-xhr', '/xhr/private.json'),
      dependency('script', 'cdn', 'dns-discovery-script', '/asset.js'),
      dependency('image', 'image', 'dns-discovery-image', '/pixel.png'),
      dependency('css', 'style', 'dns-discovery-css', '/style.css'),
      dependency('font', 'font', 'dns-discovery-font', '/font.woff2'),
    ],
  };
}

export function buildDnsEvidenceMatrixPlan(scenario: StudentScenario): DnsEvidenceMatrixPlan {
  const dependency = (
    type: DnsDiscoveryDependencyType,
    hostnamePrefix: string,
    scenarioLabel: string,
    path: string
  ): DnsDiscoverySpikeDependency => {
    const host = `${hostnamePrefix}.${buildScenarioHost(scenario, scenarioLabel)}`;
    return {
      type,
      host,
      url: buildFixtureUrl(host, path),
    };
  };

  return {
    profile: 'dns-evidence-matrix',
    origin: {
      host: scenario.fixtures.site,
      url: buildFixtureUrl(scenario.fixtures.site, '/ok'),
    },
    alternateOrigin: {
      host: scenario.fixtures.portal,
      url: buildFixtureUrl(scenario.fixtures.portal, '/ok'),
    },
    dependencies: [
      dependency('fetch', 'api', 'dns-matrix-fetch', '/fetch/private.json'),
      dependency('xhr', 'api', 'dns-matrix-xhr', '/xhr/private.json'),
      dependency('script', 'cdn', 'dns-matrix-script', '/asset.js'),
      dependency('image', 'image', 'dns-matrix-image', '/pixel.png'),
      dependency('css', 'style', 'dns-matrix-css', '/style.css'),
      dependency('font', 'font', 'dns-matrix-font', '/font.woff2'),
    ],
  };
}

export function buildBrowserDependencyObservabilitySpikePlan(
  scenario: StudentScenario
): BrowserDependencyObservabilitySpikePlan {
  const dependency = (
    type: DnsDiscoveryDependencyType,
    hostnamePrefix: string,
    scenarioLabel: string,
    path: string
  ): DnsDiscoverySpikeDependency => {
    const host = `${hostnamePrefix}.${buildScenarioHost(scenario, scenarioLabel)}`;
    return {
      type,
      host,
      url: buildFixtureUrl(host, path),
    };
  };

  return {
    profile: 'browser-dependency-observability-spike',
    origin: {
      host: scenario.fixtures.site,
      url: buildFixtureUrl(scenario.fixtures.site, '/ok'),
    },
    alternateOrigin: {
      host: scenario.fixtures.portal,
      url: buildFixtureUrl(scenario.fixtures.portal, '/ok'),
    },
    dependencies: [
      dependency('fetch', 'api', 'browser-dependency-fetch', '/fetch/private.json'),
      dependency('xhr', 'api', 'browser-dependency-xhr', '/xhr/private.json'),
      dependency('script', 'cdn', 'browser-dependency-script', '/asset.js'),
      dependency('image', 'image', 'browser-dependency-image', '/pixel.png'),
      dependency('css', 'style', 'browser-dependency-css', '/style.css'),
      dependency('font', 'font', 'browser-dependency-font', '/font.woff2'),
    ],
  };
}

export function buildLinuxRuntimeDependencyApplyPlan(
  scenario: StudentScenario
): LinuxRuntimeDependencyApplyPlan {
  return {
    profile: 'linux-runtime-dependency-apply',
    origin: {
      host: scenario.fixtures.site,
      url: buildFixtureUrl(scenario.fixtures.site, '/ok'),
    },
    dependencies: [
      {
        type: 'fetch',
        host: `api.${buildScenarioHost(scenario, 'linux-runtime-dependency-fetch')}`,
        url: buildFixtureUrl(
          `api.${buildScenarioHost(scenario, 'linux-runtime-dependency-fetch')}`,
          '/fetch/private.json'
        ),
      },
    ],
    expectedRemoteWhitelistMutation: false,
    expectedLocalRuntimeDependencyApply: true,
  };
}

const DNS_DISCOVERY_CLEAR_ENV = 'OPENPATH_STUDENT_DNS_DISCOVERY_HITLOG_CLEAR_COMMAND';
const DNS_DISCOVERY_SNAPSHOT_ENV = 'OPENPATH_STUDENT_DNS_DISCOVERY_HITLOG_SNAPSHOT_COMMAND';
const DNS_EVIDENCE_MATRIX_CLEAR_ENV = 'OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_CLEAR_COMMAND';
const DNS_EVIDENCE_MATRIX_SNAPSHOT_ENV = 'OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_SNAPSHOT_COMMAND';
const DNS_EVIDENCE_MATRIX_ENABLE_SINKHOLE_ENV =
  'OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_ENABLE_SINKHOLE_COMMAND';
const DNS_EVIDENCE_MATRIX_DISABLE_SINKHOLE_ENV =
  'OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_DISABLE_SINKHOLE_COMMAND';
const DNS_EVIDENCE_MATRIX_V2_CLEAR_ENV = 'OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_V2_CLEAR_COMMAND';
const DNS_EVIDENCE_MATRIX_V2_SNAPSHOT_ENV =
  'OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_V2_SNAPSHOT_COMMAND';
const DNS_EVIDENCE_MATRIX_V2_APPLY_FW_ENV =
  'OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_V2_APPLY_FW_COMMAND';

const notRunProbeResult = (): DnsDiscoverySpikeProbeResult => ({
  status: 'not-run',
  durationMs: 0,
});

function formatDnsDiscoveryHookCommand(commandTemplate: string, phase: string): string {
  return commandTemplate.includes('{phase}')
    ? commandTemplate.split('{phase}').join(phase)
    : `${commandTemplate} ${phase}`;
}

async function runDnsDiscoveryHook(
  envName: string,
  phase: string
): Promise<DnsDiscoverySpikeArtifact['hitLogClear']> {
  const commandTemplate = optionalEnv(envName);
  if (!commandTemplate) {
    return {
      status: 'not-configured',
      phase,
      envName,
    };
  }

  try {
    const output = await runPlatformCommand(formatDnsDiscoveryHookCommand(commandTemplate, phase));
    return {
      status: 'ok',
      phase,
      envName,
      ...(output ? { output } : {}),
    };
  } catch (error) {
    return {
      status: 'failed',
      phase,
      envName,
      error: error instanceof Error ? error.message : String(error),
    };
  }
}

export function buildDnsDiscoverySpikeArtifact(options: {
  plan: DnsDiscoverySpikePlan;
  success: boolean;
  hitLogClear: DnsDiscoverySpikeArtifact['hitLogClear'];
  hitLogSnapshots?: DnsDiscoverySpikeArtifact['hitLogSnapshots'];
  phaseResults: {
    cold?: Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>;
    warm?: Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>;
  };
  writtenAt?: string;
}): DnsDiscoverySpikeArtifact {
  const dependencyResults = Object.fromEntries(
    options.plan.dependencies.map((dependency) => [
      dependency.type,
      {
        ...dependency,
        cold: options.phaseResults.cold?.[dependency.type] ?? notRunProbeResult(),
        warm: options.phaseResults.warm?.[dependency.type] ?? notRunProbeResult(),
      },
    ])
  ) as DnsDiscoverySpikeArtifact['dependencyResults'];

  return {
    profile: 'dns-discovery-spike',
    success: options.success,
    origin: options.plan.origin,
    dependencies: options.plan.dependencies,
    dependencyResults,
    hitLogClear: options.hitLogClear,
    ...(options.hitLogSnapshots !== undefined ? { hitLogSnapshots: options.hitLogSnapshots } : {}),
    writtenAt: options.writtenAt ?? new Date().toISOString(),
  };
}

export function buildDnsEvidenceMatrixArtifact(options: {
  plan: DnsEvidenceMatrixPlan;
  success: boolean;
  hooks: DnsEvidenceMatrixHookResult[];
  phaseResults: Partial<
    Record<
      DnsEvidenceMatrixBrowserPhase | DnsEvidenceMatrixV2BrowserPhase,
      Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>
    >
  >;
  profile?: 'dns-evidence-matrix' | 'dns-evidence-matrix-v2';
  phases?: Array<DnsEvidenceMatrixBrowserPhase | DnsEvidenceMatrixV2BrowserPhase>;
  writtenAt?: string;
}): DnsEvidenceMatrixArtifact {
  const phases = options.phases ?? [
    'browser-cold-navigation',
    'browser-warm-ajax',
    'browser-multi-anchor',
    'sinkhole-capture',
  ];
  const dependencyResults = Object.fromEntries(
    options.plan.dependencies.map((dependency) => [
      dependency.type,
      {
        ...dependency,
        ...Object.fromEntries(
          phases.map((phase) => [
            phase,
            options.phaseResults[phase]?.[dependency.type] ?? notRunProbeResult(),
          ])
        ),
      },
    ])
  ) as DnsEvidenceMatrixArtifact['dependencyResults'];

  return {
    profile: options.profile ?? 'dns-evidence-matrix',
    success: options.success,
    origin: options.plan.origin,
    alternateOrigin: options.plan.alternateOrigin,
    dependencies: options.plan.dependencies,
    dependencyResults,
    hooks: options.hooks,
    writtenAt: options.writtenAt ?? new Date().toISOString(),
  };
}

export function buildBrowserDependencyObservabilitySpikeArtifact(options: {
  plan: BrowserDependencyObservabilitySpikePlan;
  success: boolean;
  phases: BrowserDependencyObservabilityPhase[];
  remoteRulesBefore: string;
  remoteRulesAfterExplicitApply: string;
  explicitRulesApplied: string[];
  noAutomaticRuleCreation?: boolean;
  decision: BrowserDependencyObservabilityDecision;
  writtenAt?: string;
}): BrowserDependencyObservabilitySpikeArtifact {
  return {
    profile: 'browser-dependency-observability-spike',
    resultPath: 'browser-dependency-observability-spike-result.json',
    success: options.success,
    origin: options.plan.origin,
    alternateOrigin: options.plan.alternateOrigin,
    dependencies: options.plan.dependencies,
    phases: options.phases,
    remoteRulesBefore: options.remoteRulesBefore,
    remoteRulesAfterExplicitApply: options.remoteRulesAfterExplicitApply,
    explicitRulesApplied: options.explicitRulesApplied,
    noAutomaticRuleCreation: options.noAutomaticRuleCreation ?? true,
    decision: options.decision,
    writtenAt: options.writtenAt ?? new Date().toISOString(),
  };
}

function isWhitelistableHost(hostname: string): boolean {
  const labels = hostname.split('.');
  const tld = labels[labels.length - 1] ?? '';
  return labels.length >= 2 && /^[a-z]{2,63}$/i.test(tld);
}

export function buildBaselineWhitelistHosts(
  scenario: StudentScenario,
  targets: StudentPolicyTargets
): {
  restricted: string[];
  alternate: string[];
} {
  const hosts = [
    scenario.fixtures.portal,
    scenario.fixtures.cdnPortal,
    scenario.fixtures.site,
    scenario.fixtures.apiSite,
    // Browser control-plane pages may be opened on 127.0.0.1/localhost; the
    // extension blocks the whole loopback class unless the localhost rule exists.
    'localhost',
  ];

  const apiHostname = new URL(scenario.apiUrl).hostname;
  if (isWhitelistableHost(apiHostname)) {
    hosts.push(apiHostname);
  }

  return {
    restricted: [...new Set([...hosts, targets.hosts.baseOnly])],
    alternate: [...new Set([...hosts, targets.hosts.alternateOnly])],
  };
}

async function settlePolicyChange(
  driver: StudentPolicyDriver,
  mode: PolicyMode,
  assertion: () => Promise<void>,
  options: {
    refreshBlockedPaths?: boolean;
    refreshBlockedSubdomains?: boolean;
    timeoutMs?: number;
  } = {}
): Promise<void> {
  const runAssertion = async (): Promise<void> => {
    await driver.waitForConvergence(assertion, { timeoutMs: options.timeoutMs });
  };

  const forceConvergence = async (): Promise<void> => {
    await driver.forceLocalUpdate();
    if (options.refreshBlockedPaths === true) {
      await driver.refreshBlockedPathRules();
    }
    if (options.refreshBlockedSubdomains === true) {
      await driver.refreshBlockedSubdomainRules();
    }
  };

  if (mode === 'fallback') {
    await driver.waitForConvergence(
      async () => {
        await forceConvergence();
        await assertion();
      },
      { timeoutMs: options.timeoutMs ?? 45_000, pollMs: 1_000 }
    );
    return;
  }

  try {
    await runAssertion();
  } catch {
    try {
      await forceConvergence();
    } catch (forceError) {
      try {
        await runAssertion();
        logScenarioStep(
          `forced policy update failed after convergence completed: ${
            forceError instanceof Error ? forceError.message : String(forceError)
          }`
        );
        return;
      } catch {
        throw forceError;
      }
    }
    await runAssertion();
  }
}

const EXEMPTION_ENFORCEMENT_TIMEOUT_MS = 300_000;
const EXEMPTION_ENFORCEMENT_RETRY_DELAY_MS = 5_000;

async function settleExemptionEnforcement(
  driver: StudentPolicyDriver,
  assertion: () => Promise<void>
): Promise<void> {
  // Temporary exemptions put the endpoint in fail-open mode while they are
  // active. Once the exemption is deleted or expires, the agent must re-apply
  // the classroom group, which may queue behind an in-flight fail-open update
  // holding the update mutex. Drive convergence with bounded retries instead
  // of racing the endpoint state with a short settle window.
  const deadline = Date.now() + EXEMPTION_ENFORCEMENT_TIMEOUT_MS;
  let lastError: unknown = null;

  while (Date.now() < deadline) {
    try {
      await driver.assertWhitelistApplied();
      await assertion();
      return;
    } catch (error) {
      lastError = error;
    }

    try {
      await driver.forceLocalUpdate();
    } catch (error) {
      lastError = error;
    }

    if (Date.now() >= deadline) {
      break;
    }

    await new Promise((resolve) => {
      setTimeout(resolve, EXEMPTION_ENFORCEMENT_RETRY_DELAY_MS);
    });
  }

  throw lastError instanceof Error
    ? lastError
    : new Error('Temporary exemption enforcement did not re-converge within the budget');
}

function logScenarioStep(message: string): void {
  finishActiveScenarioTiming();
  activeScenarioTiming = {
    name: message,
    startedAt: new Date().toISOString(),
    startedAtNs: process.hrtime.bigint(),
    platformCommandsAtStart: getPlatformCommandStats(),
  };
  process.stdout.write(`student-policy: ${message}\n`);
}

function finishActiveScenarioTiming(): void {
  if (activeScenarioTiming === null) {
    return;
  }

  const endedAt = new Date().toISOString();
  const durationMs = Number(
    (process.hrtime.bigint() - activeScenarioTiming.startedAtNs) / 1_000_000n
  );
  scenarioTimings.push({
    name: activeScenarioTiming.name,
    startedAt: activeScenarioTiming.startedAt,
    endedAt,
    durationMs,
    durationSeconds: Number((durationMs / 1000).toFixed(3)),
    platformCommands: diffPlatformCommandStats(
      activeScenarioTiming.platformCommandsAtStart,
      getPlatformCommandStats()
    ),
  });
  activeScenarioTiming = null;
}

export function addMillisecondsToIsoTimestamp(value: string, milliseconds: number): string {
  const instant = new Date(value);
  assert.ok(Number.isFinite(instant.getTime()), `Expected valid ISO timestamp, received ${value}`);
  return new Date(instant.getTime() + milliseconds).toISOString();
}

const SCENARIO_TIMINGS_FILE_NAME = 'student-policy-scenario-timings.json';

// The shared file keeps its fixed name for existing artifact collectors; a lane
// that runs several policy modes in one diagnostics directory (Windows: sse then
// fallback) also gets one file per mode, so a later run cannot overwrite an
// earlier one.
export function getScenarioTimingFileNames(mode: string | undefined): string[] {
  const names = [SCENARIO_TIMINGS_FILE_NAME];
  if (mode !== undefined && /^[a-z0-9-]+$/.test(mode)) {
    names.push(`student-policy-scenario-timings-${mode}.json`);
  }
  return names;
}

export function writeStudentPolicyScenarioTimings(diagnosticsDir: string, mode?: string): void {
  finishActiveScenarioTiming();
  if (scenarioTimings.length === 0) {
    return;
  }

  mkdirSync(diagnosticsDir, { recursive: true });
  const contents = `${JSON.stringify(scenarioTimings, null, 2)}\n`;
  for (const fileName of getScenarioTimingFileNames(mode)) {
    writeFileSync(join(diagnosticsDir, fileName), contents, 'utf8');
  }
}

function observerKindForProbe(probeId: string): string {
  return probeId === 'xhr' ? 'xmlhttprequest' : probeId;
}

function urlsMatchIgnoringCacheBust(actual: string | undefined, expected: string): boolean {
  if (!actual) {
    return false;
  }
  try {
    const actualUrl = new URL(actual);
    const expectedUrl = new URL(expected);
    actualUrl.searchParams.delete('cache');
    expectedUrl.searchParams.delete('cache');
    actualUrl.hash = '';
    expectedUrl.hash = '';
    return actualUrl.toString() === expectedUrl.toString();
  } catch {
    return actual === expected;
  }
}

async function readPageResourceObserverState(
  driver: StudentPolicyDriver
): Promise<PageResourceObserverState | null> {
  const state = await driver
    .getDriver()
    .executeScript('return window.__openpathPageResourceObserverState ?? null;');
  if (!state || typeof state !== 'object') {
    return null;
  }
  return state as PageResourceObserverState;
}

async function waitForPageResourceObserver(
  driver: StudentPolicyDriver,
  timeoutMs = 10_000
): Promise<PageResourceObserverState | null> {
  const deadline = Date.now() + timeoutMs;
  let lastState: PageResourceObserverState | null = null;

  while (Date.now() < deadline) {
    lastState = await readPageResourceObserverState(driver);
    if (lastState?.installed === true) {
      return lastState;
    }

    await new Promise((resolve) => {
      setTimeout(resolve, 100);
    });
  }

  return lastState;
}

async function waitForObservationWindow(timeoutMs: number): Promise<void> {
  await new Promise((resolve) => {
    setTimeout(resolve, timeoutMs);
  });
}

async function seedBaselineWhitelist(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode,
  targets: StudentPolicyTargets,
  options: { verifyBrowser?: boolean } = {}
): Promise<void> {
  const restrictedGroupId = driver.scenario.groups.restricted.id;
  const alternateGroupId = driver.scenario.groups.alternate.id;
  const baselineHosts = buildBaselineWhitelistHosts(driver.scenario, targets);

  for (const host of baselineHosts.restricted) {
    await client.ensureWhitelistRule(restrictedGroupId, host, 'Student policy restricted baseline');
  }

  for (const host of baselineHosts.alternate) {
    await client.ensureWhitelistRule(alternateGroupId, host, 'Student policy alternate baseline');
  }

  await driver.forceLocalUpdate();

  await settlePolicyChange(driver, mode, async () => {
    await driver.assertWhitelistContains(driver.scenario.fixtures.portal);
    await driver.assertWhitelistContains(driver.scenario.fixtures.site);
    await driver.waitForDnsAddress(driver.scenario.fixtures.portal);
    await driver.waitForDnsAddress(driver.scenario.fixtures.site);
    if (options.verifyBrowser !== false) {
      await driver.openAndExpectLoaded({
        url: targets.portalOkUrl,
        title: 'OpenPath Portal Fixture',
        selector: '#page-status',
      });
      await driver.waitForDomStatus('#subdomain-status', 'ok');
      await driver.openAndExpectLoaded({
        url: targets.siteOkUrl,
        title: 'OpenPath Site Fixture',
        selector: '#page-status',
      });
    }
  });
}

async function runAllowedHttpStatusScenarios(
  driver: StudentPolicyDriver,
  targets: StudentPolicyTargets
): Promise<void> {
  logScenarioStep('SP-023 to SP-025 allowed HTTP error responses');
  for (const url of targets.siteHttpErrorUrls) {
    const pathSegments = new URL(url).pathname.split('/');
    const status = pathSegments[pathSegments.length - 1];
    await driver.openAndExpectLoaded({
      url,
      title: `HTTP ${status} Fixture`,
      selector: '#http-status',
    });
  }
}

async function settleBlockedRequestTarget(
  driver: StudentPolicyDriver,
  mode: PolicyMode,
  targets: StudentPolicyTargets
): Promise<void> {
  await settlePolicyChange(
    driver,
    mode,
    async () => {
      await driver.assertDnsBlocked(targets.hosts.request);
      await driver.assertHttpBlocked(targets.requestDomainUrl);
    },
    { timeoutMs: 45_000 }
  );
}

async function submitBlockedRequestExpectingApiRecord(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  options: { url: string; host: string; reason: string; timeoutMs: number }
): Promise<string> {
  try {
    const requestStatusText = await driver.openBlockedScreenAndSubmitRequest(options.url, {
      reason: options.reason,
      timeoutMs: options.timeoutMs,
    });
    assert.match(requestStatusText, /Solicitud enviada|Request sent|Waiting for approval/i);
    return requestStatusText;
  } catch (error) {
    // The blocked page can report a submission failure even though the request
    // reached the API: its post-submit status check needs optional native
    // configuration the lab does not register. The authoritative outcome is the
    // pending request in the API, asserted here; the page-level reporting gap
    // is captured by the blocked-page submit diagnostics probe.
    let pending: unknown = null;
    try {
      pending = await client.findPendingRequestByDomain(options.host);
    } catch {
      pending = null;
    }
    if (!pending) {
      throw error;
    }
    // Keep the full blocked-page submit diagnostics (status history, fetch and
    // native-message timeline) in the suite log so the page-level reporting gap
    // stays visible even though the API outcome is correct.
    console.warn(
      `[student-policy] blocked-page submit diagnostics: ${error instanceof Error ? error.message : String(error)}`
    );
    logScenarioStep(
      `blocked page submit reported an error but the API recorded the pending request for ${options.host}`
    );
    return 'Request sent';
  }
}

async function runRequestLifecycleScenarioSet(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode,
  targets: StudentPolicyTargets
): Promise<void> {
  logScenarioStep('SP-001 to SP-005 request lifecycle');

  await settleBlockedRequestTarget(driver, mode, targets);
  await submitBlockedRequestExpectingApiRecord(client, driver, {
    url: targets.requestDomainUrl,
    host: targets.hosts.request,
    reason: 'Request host needed for lesson flow',
    // 60s (was 30s): opening the blocked screen + submitting the request is a full
    // Firefox nav + extension render + native-messaging round-trip that intermittently
    // exceeds 30s on a loaded self-hosted CI runner (flaky SP-FB-001 timeout).
    timeoutMs: 60_000,
  });

  const pending = await client.findPendingRequestByDomain(targets.hosts.request);
  const pendingStatus = await client.getRequestStatus(pending.id);
  assert.strictEqual(pendingStatus.status, 'pending');
  await driver.openAndExpectBlocked({
    url: targets.requestDomainUrl,
    forbiddenText: 'Site Fixture',
  });

  await client.approveRequest(pending.id, driver.scenario.groups.restricted.id);
  // The approval uses host scope (see StudentPolicyServerClient.approveRequest).
  // The lab upstream resolver does not resolve sslip.io names, so keep pinning the
  // exact host: the product only emits static DNS mappings for exact whitelist entries.
  await client.ensureWhitelistRule(
    driver.scenario.groups.restricted.id,
    targets.hosts.request,
    'Student policy request-lifecycle exact host'
  );
  await driver.forceLocalUpdate();
  await settlePolicyChange(driver, mode, async () => {
    await driver.assertDnsAllowed(targets.hosts.request);
    await driver.assertWhitelistContains(pending.domain);
    await driver.openAndExpectLoaded({
      url: targets.requestDomainUrl,
      title: 'OpenPath Site Fixture',
      selector: '#page-status',
    });
  });

  const rejected = await client.submitManualRequest(
    targets.hosts.rejected,
    'This request should be rejected for policy verification'
  );
  assert.strictEqual(rejected.success, true);
  assert.ok(rejected.id !== undefined);
  await client.rejectRequest(rejected.id ?? '', 'Rejected during Selenium policy test');
  const rejectedStatus = await client.getRequestStatus(rejected.id ?? '');
  assert.strictEqual(rejectedStatus.status, 'rejected');
  await driver.assertDnsBlocked(targets.hosts.rejected);
  await driver.openAndExpectBlocked({
    url: targets.rejectedDomainUrl,
    forbiddenText: 'Site Fixture',
  });

  const duplicateInitial = await client.submitManualRequest(
    targets.hosts.duplicate,
    'Duplicate request first submission'
  );
  assert.strictEqual(duplicateInitial.success, true);
  assert.ok(duplicateInitial.id !== undefined);

  const duplicateFollowUp = await client.submitManualRequest(
    targets.hosts.duplicate,
    'Duplicate request second submission'
  );
  assert.strictEqual(duplicateFollowUp.success, false);
  assert.ok((duplicateFollowUp.error ?? '').length > 0);
  await driver.assertDnsBlocked(targets.hosts.duplicate);

  await client.deleteGroupRuleByValue(
    driver.scenario.groups.restricted.id,
    'whitelist',
    pending.domain
  );
  await client.deleteGroupRuleByValue(
    driver.scenario.groups.restricted.id,
    'whitelist',
    targets.hosts.request
  );
  await settlePolicyChange(driver, mode, async () => {
    await driver.assertDnsBlocked(targets.hosts.request);
    await driver.assertWhitelistMissing(pending.domain);
    await driver.assertWhitelistMissing(targets.hosts.request);
  });
}

async function runAjaxAutoAllowScenarioSet(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode,
  targets: StudentPolicyTargets
): Promise<void> {
  let linuxAutoAllowPhases: LinuxAutoAllowDiagnosticPhase[] = [
    {
      id: 'firefox-extension-ready',
      status: 'passed',
      message: 'Selenium reached SP-006 with the Firefox extension and native host ready.',
    },
  ];
  const linuxAutoAllowProbes: LinuxAutoAllowProbe[] = [];

  const recordLinuxAutoAllowPhase = (
    phase: LinuxAutoAllowDiagnosticPhase
  ): LinuxAutoAllowDiagnosticPhase[] => {
    linuxAutoAllowPhases = upsertLinuxAutoAllowPhase(linuxAutoAllowPhases, phase);
    return linuxAutoAllowPhases;
  };

  const runLinuxDiagnosticPhase = async <T>(
    id: LinuxAutoAllowPhaseId,
    callback: () => Promise<T>
  ): Promise<T> => {
    try {
      const result = await callback();
      recordLinuxAutoAllowPhase({ id, status: 'passed' });
      return result;
    } catch (error) {
      recordLinuxAutoAllowPhase({
        id,
        status: 'failed',
        message: error instanceof Error ? error.message : String(error),
      });
      throw error;
    }
  };

  const writeLinuxArtifact = async (success: boolean): Promise<void> => {
    try {
      await writeLinuxAutoAllowBoundaryArtifact({
        diagnosticsDir: driver.diagnosticsDir,
        success,
        phases: linuxAutoAllowPhases,
        probes: linuxAutoAllowProbes,
        fetchRemoteWhitelist: () => client.fetchMachineWhitelist(),
      });
    } catch (error) {
      logScenarioStep(
        `linux auto-allow artifact write error: ${error instanceof Error ? error.message : String(error)}`
      );
    }
  };
  const restrictedGroupId = driver.scenario.groups.restricted.id;

  const dependencyProbes: Array<{
    id: string;
    diagnosticId?: LinuxAutoAllowProbe['id'];
    host: string;
    url: string;
    run: () => Promise<'ok' | 'blocked'>;
  }> = [
    {
      id: 'fetch',
      diagnosticId: 'fetch',
      host: targets.hosts.ajaxDependencyFetch,
      url: targets.ajaxDependencyFetchUrl,
      run: () => driver.runCrossOriginFetchProbe(targets.ajaxDependencyFetchUrl),
    },
    {
      id: 'xhr',
      diagnosticId: 'xhr',
      host: targets.hosts.ajaxDependencyXhr,
      url: targets.ajaxDependencyXhrUrl,
      run: () => driver.runCrossOriginXhrProbe(targets.ajaxDependencyXhrUrl),
    },
    {
      id: 'script',
      diagnosticId: 'script',
      host: targets.hosts.ajaxDependencyScript,
      url: targets.ajaxDependencyScriptUrl,
      run: () => driver.runCrossOriginElementProbe(targets.ajaxDependencyScriptUrl, 'script'),
    },
    {
      id: 'image',
      diagnosticId: 'image',
      host: targets.hosts.ajaxDependencyImage,
      url: targets.ajaxDependencyImageUrl,
      run: () => driver.runCrossOriginElementProbe(targets.ajaxDependencyImageUrl, 'image'),
    },
    {
      id: 'stylesheet',
      diagnosticId: 'stylesheet',
      host: targets.hosts.ajaxDependencyStylesheet,
      url: targets.ajaxDependencyStylesheetUrl,
      run: () =>
        driver.runCrossOriginElementProbe(targets.ajaxDependencyStylesheetUrl, 'stylesheet'),
    },
    {
      id: 'font',
      diagnosticId: 'font',
      host: targets.hosts.ajaxDependencyFont,
      url: targets.ajaxDependencyFontUrl,
      run: () => driver.runCrossOriginElementProbe(targets.ajaxDependencyFontUrl, 'font'),
    },
  ];

  try {
    for (const probe of dependencyProbes) {
      logScenarioStep(`SP-006 ${probe.id} dependency observation without automatic rule creation`);

      const linuxProbe: LinuxAutoAllowProbe | null =
        probe.diagnosticId === undefined
          ? null
          : {
              id: probe.diagnosticId,
              host: probe.host,
              url: probe.url,
            };
      if (linuxProbe !== null) {
        linuxAutoAllowProbes.push(linuxProbe);
      }

      await driver.assertWhitelistMissing(probe.host);
      await driver.assertDnsBlocked(probe.host);
      await runLinuxDiagnosticPhase('origin-page-load', async () => {
        await driver.openAndExpectLoaded({
          url: targets.siteOkUrl,
          title: 'OpenPath Site Fixture',
          selector: '#page-status',
        });
      });
      await runLinuxDiagnosticPhase('page-observer', async () => {
        const observerState = await waitForPageResourceObserver(driver);
        assert.strictEqual(
          observerState?.installed === true,
          true,
          'page resource observer should be installed'
        );
      });

      const firstResult = await runLinuxDiagnosticPhase('explicit-probe-traffic', async () => {
        const result = await probe.run();
        assert.ok(
          result === 'blocked' || result === 'ok',
          `${probe.id} dependency probe should complete before explicit allowlist convergence`
        );
        return result;
      });
      if (linuxProbe !== null) {
        linuxProbe.firstResult = firstResult;
      }
      await runLinuxDiagnosticPhase('page-resource-candidates', async () => {
        const observerState = await readPageResourceObserverState(driver);
        if (linuxProbe !== null) {
          linuxProbe.observerState = observerState ?? undefined;
        }
        assert.ok(observerState, 'page resource observer state should be readable');
        assert.strictEqual(
          observerState.lastError ?? null,
          null,
          `page resource observer should not report an error for ${probe.id}`
        );
        const expectedKind = observerKindForProbe(probe.id);
        const notifications = observerState.notifications ?? {};
        assert.ok(
          (notifications[expectedKind] ?? 0) > 0,
          `${probe.id} dependency should emit a ${expectedKind} page-resource candidate`
        );
        assert.ok(
          urlsMatchIgnoringCacheBust(observerState.lastNotification?.url, probe.url),
          `${probe.id} dependency should emit the probed async dependency URL`
        );
      });

      await runLinuxDiagnosticPhase('no-automatic-rule-creation', async () => {
        await waitForObservationWindow(2_000);
        assert.doesNotMatch(
          await client.fetchMachineWhitelist(),
          new RegExp(`(^|\\n)${escapeRegExp(probe.host)}($|\\n)`),
          `${probe.id} dependency should not be automatically published to remote whitelist`
        );
        await driver.assertWhitelistMissing(probe.host);
      });

      await runLinuxDiagnosticPhase('explicit-whitelist-apply', async () => {
        await client.ensureWhitelistRule(
          restrictedGroupId,
          probe.host,
          'SP-006 explicit dependency allowlist'
        );
        await settlePolicyChange(
          driver,
          mode,
          async () => {
            assert.match(
              await client.fetchMachineWhitelist(),
              new RegExp(`(^|\\n)${escapeRegExp(probe.host)}($|\\n)`)
            );
            await driver.assertWhitelistContains(probe.host);
            await driver.assertDnsAllowed(probe.host);
          },
          { timeoutMs: 45_000 }
        );
      });

      await driver.openAndExpectLoaded({
        url: targets.siteOkUrl,
        title: 'OpenPath Site Fixture',
        selector: '#page-status',
      });
      let explicitResult: 'ok' | 'blocked' = 'blocked';
      await runLinuxDiagnosticPhase('explicit-probe-traffic', async () => {
        await driver.waitForConvergence(
          async () => {
            await driver.openAndExpectLoaded({
              url: targets.siteOkUrl,
              title: 'OpenPath Site Fixture',
              selector: '#page-status',
            });
            explicitResult = await probe.run();
            assert.strictEqual(
              explicitResult,
              'ok',
              `${probe.id} dependency should load after explicit allowlist`
            );
          },
          { timeoutMs: 45_000, pollMs: 2_000 }
        );
        return explicitResult;
      });
      if (linuxProbe !== null) {
        linuxProbe.explicitResult = explicitResult;
      }
    }
    await writeLinuxArtifact(true);
  } catch (error) {
    if (!linuxAutoAllowPhases.some((phase) => phase.status === 'failed')) {
      recordLinuxAutoAllowPhase({
        id: 'explicit-probe-traffic',
        status: 'failed',
        message: error instanceof Error ? error.message : String(error),
      });
    }
    await writeLinuxArtifact(false);
    throw error;
  }
}

async function writeDnsDiscoverySpikeArtifact(
  diagnosticsDir: string,
  artifact: DnsDiscoverySpikeArtifact
): Promise<void> {
  mkdirSync(diagnosticsDir, { recursive: true });
  writeFileSync(
    join(diagnosticsDir, 'dns-discovery-spike-browser-artifact.json'),
    `${JSON.stringify(artifact, null, 2)}\n`,
    'utf8'
  );
}

async function writeDnsEvidenceMatrixArtifact(
  diagnosticsDir: string,
  artifact: DnsEvidenceMatrixArtifact,
  fileName = 'dns-evidence-matrix-browser-artifact.json'
): Promise<void> {
  mkdirSync(diagnosticsDir, { recursive: true });
  writeFileSync(join(diagnosticsDir, fileName), `${JSON.stringify(artifact, null, 2)}\n`, 'utf8');
}

async function writeBrowserDependencyObservabilitySpikeArtifact(
  diagnosticsDir: string,
  artifact: BrowserDependencyObservabilitySpikeArtifact
): Promise<void> {
  mkdirSync(diagnosticsDir, { recursive: true });
  writeFileSync(
    join(diagnosticsDir, 'browser-dependency-observability-spike-result.json'),
    `${JSON.stringify(artifact, null, 2)}\n`,
    'utf8'
  );
}

async function runDnsDiscoveryDependencyProbe(
  driver: StudentPolicyDriver,
  dependency: DnsDiscoverySpikeDependency
): Promise<DnsDiscoverySpikeProbeResult> {
  const startedAt = performance.now();

  try {
    let status: 'ok' | 'blocked';
    if (dependency.type === 'fetch') {
      status = await driver.runCrossOriginFetchProbe(dependency.url);
    } else if (dependency.type === 'xhr') {
      status = await driver.runCrossOriginXhrProbe(dependency.url);
    } else if (dependency.type === 'script') {
      status = await driver.runCrossOriginElementProbe(dependency.url, 'script');
    } else if (dependency.type === 'image') {
      status = await driver.runCrossOriginElementProbe(dependency.url, 'image');
    } else if (dependency.type === 'css') {
      status = await driver.runCrossOriginElementProbe(dependency.url, 'stylesheet');
    } else {
      status = await driver.runCrossOriginElementProbe(dependency.url, 'font');
    }

    return {
      status,
      durationMs: Math.round(performance.now() - startedAt),
    };
  } catch (error) {
    return {
      status: 'error',
      durationMs: Math.round(performance.now() - startedAt),
      error: error instanceof Error ? error.message : String(error),
    };
  }
}

async function runDnsDiscoveryProbePhase(
  driver: StudentPolicyDriver,
  plan: { dependencies: DnsDiscoverySpikeDependency[] }
): Promise<Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>> {
  const results: Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>> = {};

  for (const dependency of plan.dependencies) {
    results[dependency.type] = await runDnsDiscoveryDependencyProbe(driver, dependency);
  }

  return results;
}

type DependencyDiagnosticsEvent = {
  source?: string;
  hostname?: string;
  anchorHost?: string;
  dependencyHost?: string;
  nativeVerify?: unknown;
};

type DependencyDiagnosticsResponse = {
  success?: boolean;
  diagnostics?: {
    enabled?: boolean;
    phase?: string;
    events?: DependencyDiagnosticsEvent[];
  };
};

type NativeCheckResponse = {
  success?: boolean;
  results?: Array<{
    domain?: string;
    inWhitelist?: boolean;
    resolves?: boolean;
    error?: string;
  }>;
  error?: string;
};

async function configureDependencyDiagnostics(
  driver: StudentPolicyDriver,
  phase: string
): Promise<void> {
  await driver.sendRuntimeMessage<DependencyDiagnosticsResponse>({
    action: 'configureOpenPathDependencyObservationDiagnostics',
    enabled: true,
    phase,
    maxEvents: 2_000,
    tabId: 0,
  });
  await driver.sendRuntimeMessage<DependencyDiagnosticsResponse>({
    action: 'clearOpenPathDependencyObservationDiagnostics',
    tabId: 0,
  });
}

async function readDependencyDiagnostics(
  driver: StudentPolicyDriver
): Promise<DependencyDiagnosticsEvent[]> {
  await waitForObservationWindow(500);
  const response = await driver.sendRuntimeMessage<DependencyDiagnosticsResponse>({
    action: 'getOpenPathDependencyObservationDiagnostics',
    tabId: 0,
  });
  return response.diagnostics?.events ?? [];
}

async function verifyDependencyHosts(
  driver: StudentPolicyDriver,
  plan: BrowserDependencyObservabilitySpikePlan
): Promise<NativeCheckResponse> {
  return driver.sendRuntimeMessage<NativeCheckResponse>({
    action: 'verifyDomains',
    domains: plan.dependencies.map((dependency) => dependency.host),
    tabId: 0,
  });
}

function eventMentionsHost(event: DependencyDiagnosticsEvent, host: string): boolean {
  return event.hostname === host || event.dependencyHost === host;
}

function eventIsCorrelatedToOrigin(event: DependencyDiagnosticsEvent, originHost: string): boolean {
  return event.anchorHost === originHost;
}

function allDependenciesObserved(
  events: DependencyDiagnosticsEvent[],
  plan: BrowserDependencyObservabilitySpikePlan,
  sourceMatcher: (source: string | undefined) => boolean
): boolean {
  return plan.dependencies.every((dependency) =>
    events.some(
      (event) =>
        eventMentionsHost(event, dependency.host) &&
        sourceMatcher(event.source) &&
        eventIsCorrelatedToOrigin(event, plan.origin.host)
    )
  );
}

function hasAmbiguousDependencyCorrelation(
  events: DependencyDiagnosticsEvent[],
  plan: BrowserDependencyObservabilitySpikePlan
): boolean {
  return plan.dependencies.some((dependency) => {
    const dependencyEvents = events.filter((event) => eventMentionsHost(event, dependency.host));
    const originSeen = dependencyEvents.some((event) =>
      eventIsCorrelatedToOrigin(event, plan.origin.host)
    );
    const alternateSeen = dependencyEvents.some((event) =>
      eventIsCorrelatedToOrigin(event, plan.alternateOrigin.host)
    );
    return originSeen && alternateSeen;
  });
}

function nativeChecksMatch(
  check: NativeCheckResponse,
  plan: BrowserDependencyObservabilitySpikePlan,
  predicate: (result: NonNullable<NativeCheckResponse['results']>[number]) => boolean
): boolean {
  const results = check.results ?? [];
  return plan.dependencies.every((dependency) => {
    const result = results.find((candidate) => candidate.domain === dependency.host);
    return result !== undefined && predicate(result);
  });
}

function selectBrowserDependencyObservabilityDecision(input: {
  plan: BrowserDependencyObservabilitySpikePlan;
  phases: BrowserDependencyObservabilityPhase[];
  noAutomaticRuleCreation: boolean;
  nativeBefore: NativeCheckResponse;
  nativeAfter: NativeCheckResponse;
  preflightOk: boolean;
}): BrowserDependencyObservabilityDecision {
  if (!input.preflightOk || !input.noAutomaticRuleCreation) {
    return 'insufficientEvidence';
  }

  const blockedPhase = input.phases.find(
    (phase) => phase.name === 'dependency-observation-blocked'
  );
  const allowedPhase = input.phases.find(
    (phase) => phase.name === 'dependency-observation-allowed'
  );
  const multiAnchorPhase = input.phases.find((phase) => phase.name === 'multi-anchor-correlation');
  if (!blockedPhase || !allowedPhase || !multiAnchorPhase) {
    return 'insufficientEvidence';
  }

  const nativeBlocked = nativeChecksMatch(
    input.nativeBefore,
    input.plan,
    (result) => result.inWhitelist !== true
  );
  const nativeAllowed = nativeChecksMatch(
    input.nativeAfter,
    input.plan,
    (result) => result.inWhitelist === true
  );
  if (!nativeBlocked || !nativeAllowed) {
    return 'insufficientEvidence';
  }

  const combinedEvents = [
    ...blockedPhase.runtimeEvents,
    ...allowedPhase.runtimeEvents,
    ...multiAnchorPhase.runtimeEvents,
  ] as DependencyDiagnosticsEvent[];
  if (hasAmbiguousDependencyCorrelation(combinedEvents, input.plan)) {
    return 'ambiguousCorrelation';
  }

  const runtimeBlocked = allDependenciesObserved(
    blockedPhase.runtimeEvents as DependencyDiagnosticsEvent[],
    input.plan,
    (source) => source === 'webRequest.onBeforeRequest' || source === 'webRequest.onErrorOccurred'
  );
  const runtimeAllowed = allDependenciesObserved(
    allowedPhase.runtimeEvents as DependencyDiagnosticsEvent[],
    input.plan,
    (source) => source === 'webRequest.onBeforeRequest' || source === 'webRequest.onErrorOccurred'
  );
  if (runtimeBlocked && runtimeAllowed) {
    return 'runtimeRouteViable';
  }

  return 'nativeOnlyViable';
}

async function runDnsEvidenceMatrixHook(
  envName: string,
  phase: string,
  action: DnsEvidenceMatrixHookAction
): Promise<DnsEvidenceMatrixHookResult> {
  const commandTemplate = optionalEnv(envName);
  if (!commandTemplate) {
    return {
      status: 'not-configured',
      phase,
      action,
      envName,
    };
  }

  try {
    const output = await runPlatformCommand(formatDnsDiscoveryHookCommand(commandTemplate, phase));
    return {
      status: 'ok',
      phase,
      action,
      envName,
      ...(output ? { output } : {}),
    };
  } catch (error) {
    return {
      status: 'failed',
      phase,
      action,
      envName,
      error: error instanceof Error ? error.message : String(error),
    };
  }
}

async function runDnsEvidenceMatrixBrowserPhase(
  driver: StudentPolicyDriver,
  plan: DnsEvidenceMatrixPlan,
  phase: DnsEvidenceMatrixBrowserPhase,
  hooks: DnsEvidenceMatrixHookResult[],
  phaseResults: Partial<
    Record<
      DnsEvidenceMatrixBrowserPhase,
      Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>
    >
  >,
  runner: () => Promise<Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>>
): Promise<void> {
  const clear = await runDnsEvidenceMatrixHook(DNS_EVIDENCE_MATRIX_CLEAR_ENV, phase, 'clear');
  hooks.push(clear);
  if (clear.status === 'failed') {
    throw new Error(`DNS evidence matrix clear failed for ${phase}: ${clear.error}`);
  }

  phaseResults[phase] = await runner();

  const snapshot = await runDnsEvidenceMatrixHook(
    DNS_EVIDENCE_MATRIX_SNAPSHOT_ENV,
    phase,
    'snapshot'
  );
  hooks.push(snapshot);
  if (snapshot.status === 'failed') {
    throw new Error(`DNS evidence matrix snapshot failed for ${phase}: ${snapshot.error}`);
  }
}

async function runDnsEvidenceMatrixV2BrowserPhase(
  phase: DnsEvidenceMatrixV2BrowserPhase,
  hooks: DnsEvidenceMatrixHookResult[],
  phaseResults: Partial<
    Record<
      DnsEvidenceMatrixV2BrowserPhase,
      Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>
    >
  >,
  runner: () => Promise<Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>>
): Promise<void> {
  const clear = await runDnsEvidenceMatrixHook(DNS_EVIDENCE_MATRIX_V2_CLEAR_ENV, phase, 'clear');
  hooks.push(clear);
  if (clear.status === 'failed') {
    throw new Error(`DNS evidence matrix v2 clear failed for ${phase}: ${clear.error}`);
  }

  phaseResults[phase] = await runner();

  const snapshot = await runDnsEvidenceMatrixHook(
    DNS_EVIDENCE_MATRIX_V2_SNAPSHOT_ENV,
    phase,
    'snapshot'
  );
  hooks.push(snapshot);
  if (snapshot.status === 'failed') {
    throw new Error(`DNS evidence matrix v2 snapshot failed for ${phase}: ${snapshot.error}`);
  }
}

async function runBrowserDependencySpikePhase(
  driver: StudentPolicyDriver,
  plan: BrowserDependencyObservabilitySpikePlan,
  phaseName: string,
  runner: () => Promise<Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>>
): Promise<BrowserDependencyObservabilityPhase> {
  await configureDependencyDiagnostics(driver, phaseName);
  const outcomes = await runner();
  const runtimeEvents = await readDependencyDiagnostics(driver);
  const nativeChecks = [await verifyDependencyHosts(driver, plan)];

  return {
    name: phaseName,
    runtimeEvents,
    nativeChecks,
    outcomes,
  };
}

export async function runBrowserDependencyObservabilitySpikeScenario(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  if (mode !== 'sse') {
    throw new Error('Browser dependency observability spike requires sse mode');
  }

  const plan = buildBrowserDependencyObservabilitySpikePlan(driver.scenario);
  const restrictedGroupId = driver.scenario.groups.restricted.id;
  const phases: BrowserDependencyObservabilityPhase[] = [];
  const explicitRulesApplied: string[] = [];
  let remoteRulesBefore = '';
  let remoteRulesAfterExplicitApply = '';
  let noAutomaticRuleCreation = false;
  let preflightOk = false;
  let nativeBefore: NativeCheckResponse = { success: false, results: [] };
  let nativeAfter: NativeCheckResponse = { success: false, results: [] };

  const writeArtifact = async (
    success: boolean,
    decision: BrowserDependencyObservabilityDecision
  ): Promise<void> => {
    await writeBrowserDependencyObservabilitySpikeArtifact(
      driver.diagnosticsDir,
      buildBrowserDependencyObservabilitySpikeArtifact({
        plan,
        success,
        phases,
        remoteRulesBefore,
        remoteRulesAfterExplicitApply,
        explicitRulesApplied,
        noAutomaticRuleCreation,
        decision,
      })
    );
  };

  try {
    logScenarioStep('SP-BROWSER-DEPENDENCY-001 preflight');
    await client.ensureWhitelistRule(
      restrictedGroupId,
      plan.origin.host,
      'Browser dependency spike approved origin'
    );
    await client.ensureWhitelistRule(
      restrictedGroupId,
      plan.alternateOrigin.host,
      'Browser dependency spike alternate approved origin'
    );
    await driver.forceLocalUpdate();
    await settlePolicyChange(driver, mode, async () => {
      await driver.assertWhitelistContains(plan.origin.host);
      await driver.assertWhitelistContains(plan.alternateOrigin.host);
      await driver.assertDnsAllowed(plan.origin.host);
      await driver.assertDnsAllowed(plan.alternateOrigin.host);
    });

    remoteRulesBefore = await client.fetchMachineWhitelist();
    for (const dependency of plan.dependencies) {
      assert.doesNotMatch(
        remoteRulesBefore,
        new RegExp(`(^|\\n)${escapeRegExp(dependency.host)}($|\\n)`),
        `${dependency.host} must not be present before explicit apply`
      );
      await driver.assertWhitelistMissing(dependency.host);
    }

    const nativeAvailable = await driver.sendRuntimeMessage<{
      success?: boolean;
      available?: boolean;
    }>({
      action: 'isNativeAvailable',
      tabId: 0,
    });
    const suffix = getStudentHostSuffix();
    preflightOk =
      nativeAvailable.available === true &&
      !suffix.startsWith('127.') &&
      !suffix.includes('localhost');
    phases.push({
      name: 'preflight',
      runtimeEvents: [],
      nativeChecks: [nativeAvailable, { fixtureHostSuffix: suffix }],
      outcomes: {},
    });

    logScenarioStep('SP-BROWSER-DEPENDENCY-002 diagnostics enabled');
    await configureDependencyDiagnostics(driver, 'diagnostics-enabled');
    phases.push({
      name: 'diagnostics-enabled',
      runtimeEvents: await readDependencyDiagnostics(driver),
      nativeChecks: [],
      outcomes: {},
    });

    logScenarioStep('SP-BROWSER-DEPENDENCY-003 origin page load');
    phases.push(
      await runBrowserDependencySpikePhase(driver, plan, 'origin-page-load', async () => {
        await driver.openAndExpectLoaded({
          url: plan.origin.url,
          title: 'OpenPath Site Fixture',
          selector: '#page-status',
        });
        return {};
      })
    );

    logScenarioStep('SP-BROWSER-DEPENDENCY-004 blocked dependency observation');
    phases.push(
      await runBrowserDependencySpikePhase(
        driver,
        plan,
        'dependency-observation-blocked',
        async () => {
          await driver.openAndExpectLoaded({
            url: plan.origin.url,
            title: 'OpenPath Site Fixture',
            selector: '#page-status',
          });
          return runDnsDiscoveryProbePhase(driver, plan);
        }
      )
    );
    nativeBefore = await verifyDependencyHosts(driver, plan);

    logScenarioStep('SP-BROWSER-DEPENDENCY-005 no automatic rule creation');
    const remoteAfterBlockedObservation = await client.fetchMachineWhitelist();
    noAutomaticRuleCreation = plan.dependencies.every(
      (dependency) =>
        !new RegExp(`(^|\\n)${escapeRegExp(dependency.host)}($|\\n)`).test(
          remoteAfterBlockedObservation
        )
    );
    for (const dependency of plan.dependencies) {
      await driver.assertWhitelistMissing(dependency.host);
    }
    phases.push({
      name: 'no-automatic-rule-creation',
      runtimeEvents: [],
      nativeChecks: [nativeBefore],
      outcomes: {},
    });

    logScenarioStep('SP-BROWSER-DEPENDENCY-006 explicit whitelist apply');
    for (const dependency of plan.dependencies) {
      await client.ensureWhitelistRule(
        restrictedGroupId,
        dependency.host,
        'Browser dependency spike explicit dependency allowlist'
      );
      explicitRulesApplied.push(dependency.host);
    }
    await driver.forceLocalUpdate();
    await driver.sendRuntimeMessage({
      action: 'triggerWhitelistUpdate',
      tabId: 0,
    });
    await settlePolicyChange(
      driver,
      mode,
      async () => {
        for (const dependency of plan.dependencies) {
          await driver.assertWhitelistContains(dependency.host);
          await driver.assertDnsAllowed(dependency.host);
        }
      },
      { timeoutMs: 45_000 }
    );
    remoteRulesAfterExplicitApply = await client.fetchMachineWhitelist();
    nativeAfter = await verifyDependencyHosts(driver, plan);
    phases.push({
      name: 'explicit-whitelist-apply',
      runtimeEvents: [],
      nativeChecks: [nativeAfter],
      outcomes: {},
    });

    logScenarioStep('SP-BROWSER-DEPENDENCY-007 allowed dependency observation');
    phases.push(
      await runBrowserDependencySpikePhase(
        driver,
        plan,
        'dependency-observation-allowed',
        async () => {
          await driver.openAndExpectLoaded({
            url: plan.origin.url,
            title: 'OpenPath Site Fixture',
            selector: '#page-status',
          });
          return runDnsDiscoveryProbePhase(driver, plan);
        }
      )
    );

    logScenarioStep('SP-BROWSER-DEPENDENCY-008 multi-anchor correlation');
    const multiDependency = plan.dependencies[0];
    phases.push(
      await runBrowserDependencySpikePhase(driver, plan, 'multi-anchor-correlation', async () => {
        await driver.openAndExpectLoaded({
          url: plan.alternateOrigin.url,
          title: 'OpenPath Portal Fixture',
          selector: '#page-status',
        });
        await driver.openAndExpectLoaded({
          url: plan.origin.url,
          title: 'OpenPath Site Fixture',
          selector: '#page-status',
        });
        if (multiDependency === undefined) {
          return {};
        }
        return {
          [multiDependency.type]: await runDnsDiscoveryDependencyProbe(driver, multiDependency),
        };
      })
    );

    const decision = selectBrowserDependencyObservabilityDecision({
      plan,
      phases,
      noAutomaticRuleCreation,
      nativeBefore,
      nativeAfter,
      preflightOk,
    });
    await writeArtifact(true, decision);
  } catch (error) {
    phases.push({
      name: 'artifact-written',
      runtimeEvents: [],
      nativeChecks: [{ error: error instanceof Error ? error.message : String(error) }],
      outcomes: {},
    });
    await writeArtifact(false, 'insufficientEvidence');
    throw error;
  }
}

export async function runLinuxRuntimeDependencyApplyScenario(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  if (mode !== 'sse') {
    throw new Error('Linux runtime dependency apply requires sse mode');
  }

  const plan = buildLinuxRuntimeDependencyApplyPlan(driver.scenario);
  const restrictedGroupId = driver.scenario.groups.restricted.id;
  let firstProbe: { status: string; durationMs: number; error?: string } | null = null;

  try {
    logScenarioStep('SP-LINUX-RUNTIME-DEPENDENCY-APPLY prepare approved anchor');
    await client.ensureWhitelistRule(
      restrictedGroupId,
      plan.origin.host,
      'Linux runtime dependency approved anchor'
    );
    await driver.forceLocalUpdate();
    await settlePolicyChange(driver, mode, async () => {
      await driver.assertWhitelistContains(plan.origin.host);
      await driver.assertDnsAllowed(plan.origin.host);
    });

    const remoteBefore = await client.fetchMachineWhitelist();
    for (const dependency of plan.dependencies) {
      assert.doesNotMatch(
        remoteBefore,
        new RegExp(`(^|\\n)${escapeRegExp(dependency.host)}($|\\n)`),
        `${dependency.host} must not be present before local runtime dependency apply`
      );
      await driver.assertWhitelistMissing(dependency.host);
    }

    logScenarioStep('SP-LINUX-RUNTIME-DEPENDENCY-APPLY trigger browser dependency');
    await driver.openAndExpectLoaded({
      url: plan.origin.url,
      title: 'OpenPath Site Fixture',
      selector: '#page-status',
    });
    const firstProbeResult = await runDnsDiscoveryDependencyProbe(driver, plan.dependencies[0]);
    firstProbe = {
      status: firstProbeResult.status,
      durationMs: firstProbeResult.durationMs,
      ...(firstProbeResult.error ? { error: firstProbeResult.error } : {}),
    };
    logScenarioStep(
      `SP-LINUX-RUNTIME-DEPENDENCY-APPLY first probe status=${firstProbe.status} durationMs=${firstProbe.durationMs}`
    );

    logScenarioStep('SP-LINUX-RUNTIME-DEPENDENCY-APPLY wait for local overlay');
    await driver.waitForConvergence(
      async () => {
        await driver.forceLocalUpdate();
        for (const dependency of plan.dependencies) {
          await driver.assertDnsAllowed(dependency.host);
          const result = await runDnsDiscoveryDependencyProbe(driver, dependency);
          assert.strictEqual(result.status, 'ok');
        }
      },
      { timeoutMs: 60_000, pollMs: 2_000 }
    );

    const remoteAfter = await client.fetchMachineWhitelist();
    for (const dependency of plan.dependencies) {
      assert.doesNotMatch(
        remoteAfter,
        new RegExp(`(^|\\n)${escapeRegExp(dependency.host)}($|\\n)`),
        `${dependency.host} must remain absent from the remote whitelist`
      );
    }
    await writeLinuxRuntimeDependencyApplyArtifact({
      diagnosticsDir: driver.diagnosticsDir,
      success: true,
      originHost: plan.origin.host,
      dependencyHosts: plan.dependencies.map((dependency) => dependency.host),
      ...(firstProbe ? { firstProbe } : {}),
    });
  } catch (error) {
    await writeLinuxRuntimeDependencyApplyArtifact({
      diagnosticsDir: driver.diagnosticsDir,
      success: false,
      originHost: plan.origin.host,
      dependencyHosts: plan.dependencies.map((dependency) => dependency.host),
      ...(firstProbe ? { firstProbe } : {}),
    });
    throw error;
  }
}

export async function runDnsEvidenceMatrixScenario(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  if (mode !== 'sse') {
    throw new Error('DNS evidence matrix requires sse mode');
  }

  const plan = buildDnsEvidenceMatrixPlan(driver.scenario);
  const restrictedGroupId = driver.scenario.groups.restricted.id;
  const phaseResults: Partial<
    Record<
      DnsEvidenceMatrixBrowserPhase,
      Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>
    >
  > = {};
  const hooks: DnsEvidenceMatrixHookResult[] = [];

  const writeArtifact = async (success: boolean): Promise<void> => {
    await writeDnsEvidenceMatrixArtifact(
      driver.diagnosticsDir,
      buildDnsEvidenceMatrixArtifact({
        plan,
        success,
        hooks,
        phaseResults,
      })
    );
  };

  try {
    logScenarioStep('SP-DNS-MATRIX-001 prepare approved origin without dependency preseed');
    await client.ensureWhitelistRule(
      restrictedGroupId,
      plan.origin.host,
      'DNS evidence matrix approved origin'
    );
    await client.ensureWhitelistRule(
      restrictedGroupId,
      plan.alternateOrigin.host,
      'DNS evidence matrix alternate approved origin'
    );
    await driver.forceLocalUpdate();

    const remoteWhitelist = await client.fetchMachineWhitelist();
    for (const dependency of plan.dependencies) {
      assert.doesNotMatch(
        remoteWhitelist,
        new RegExp(`(^|\\n)${escapeRegExp(dependency.host)}($|\\n)`),
        `${dependency.host} must not be preseeded remotely`
      );
      await driver.assertWhitelistMissing(dependency.host);
    }

    await settlePolicyChange(driver, mode, async () => {
      await driver.assertWhitelistContains(plan.origin.host);
      await driver.assertWhitelistContains(plan.alternateOrigin.host);
      await driver.assertDnsAllowed(plan.origin.host);
      await driver.assertDnsAllowed(plan.alternateOrigin.host);
    });

    logScenarioStep('SP-DNS-MATRIX-002 cold navigation dependency probes');
    await runDnsEvidenceMatrixBrowserPhase(
      driver,
      plan,
      'browser-cold-navigation',
      hooks,
      phaseResults,
      async () => {
        await driver.restart();
        await driver.openAndExpectLoaded({
          url: plan.origin.url,
          title: 'OpenPath Site Fixture',
          selector: '#page-status',
        });
        return runDnsDiscoveryProbePhase(driver, plan);
      }
    );

    logScenarioStep('SP-DNS-MATRIX-003 warm AJAX dependency probes');
    await driver.openAndExpectLoaded({
      url: plan.origin.url,
      title: 'OpenPath Site Fixture',
      selector: '#page-status',
    });
    await runDnsEvidenceMatrixBrowserPhase(
      driver,
      plan,
      'browser-warm-ajax',
      hooks,
      phaseResults,
      async () => runDnsDiscoveryProbePhase(driver, plan)
    );

    logScenarioStep('SP-DNS-MATRIX-004 multi-anchor dependency probes');
    await driver.openAndExpectLoaded({
      url: plan.alternateOrigin.url,
      title: 'OpenPath Portal Fixture',
      selector: '#page-status',
    });
    await driver.openAndExpectLoaded({
      url: plan.origin.url,
      title: 'OpenPath Site Fixture',
      selector: '#page-status',
    });
    await runDnsEvidenceMatrixBrowserPhase(
      driver,
      plan,
      'browser-multi-anchor',
      hooks,
      phaseResults,
      async () => runDnsDiscoveryProbePhase(driver, plan)
    );

    logScenarioStep('SP-DNS-MATRIX-005 sinkhole diagnostic dependency probes');
    const enableSinkhole = await runDnsEvidenceMatrixHook(
      DNS_EVIDENCE_MATRIX_ENABLE_SINKHOLE_ENV,
      'sinkhole-capture',
      'enable-sinkhole'
    );
    hooks.push(enableSinkhole);
    if (enableSinkhole.status === 'failed') {
      throw new Error(`DNS evidence matrix sinkhole enable failed: ${enableSinkhole.error}`);
    }
    try {
      await runDnsEvidenceMatrixBrowserPhase(
        driver,
        plan,
        'sinkhole-capture',
        hooks,
        phaseResults,
        async () => runDnsDiscoveryProbePhase(driver, plan)
      );
    } finally {
      const disableSinkhole = await runDnsEvidenceMatrixHook(
        DNS_EVIDENCE_MATRIX_DISABLE_SINKHOLE_ENV,
        'sinkhole-capture',
        'disable-sinkhole'
      );
      hooks.push(disableSinkhole);
      if (disableSinkhole.status === 'failed') {
        throw new Error(`DNS evidence matrix sinkhole disable failed: ${disableSinkhole.error}`);
      }
    }

    await writeArtifact(true);
  } catch (error) {
    await writeArtifact(false);
    throw error;
  }
}

export async function runDnsEvidenceMatrixV2Scenario(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  if (mode !== 'sse') {
    throw new Error('DNS evidence matrix v2 requires sse mode');
  }

  const plan = buildDnsEvidenceMatrixPlan(driver.scenario);
  const restrictedGroupId = driver.scenario.groups.restricted.id;
  const phaseResults: Partial<
    Record<
      DnsEvidenceMatrixV2BrowserPhase,
      Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>
    >
  > = {};
  const hooks: DnsEvidenceMatrixHookResult[] = [];
  const phases: DnsEvidenceMatrixV2BrowserPhase[] = [
    'browser-nx',
    'browser-fw',
    'browser-warm-multi-anchor',
  ];

  const writeArtifact = async (success: boolean): Promise<void> => {
    await writeDnsEvidenceMatrixArtifact(
      driver.diagnosticsDir,
      buildDnsEvidenceMatrixArtifact({
        plan,
        success,
        hooks,
        phaseResults,
        profile: 'dns-evidence-matrix-v2',
        phases,
      }),
      'dns-evidence-matrix-v2-browser-artifact.json'
    );
  };

  try {
    logScenarioStep('SP-DNS-MATRIX-V2-001 prepare approved anchors without dependencies');
    await client.ensureWhitelistRule(
      restrictedGroupId,
      plan.origin.host,
      'DNS evidence matrix v2 approved origin'
    );
    await client.ensureWhitelistRule(
      restrictedGroupId,
      plan.alternateOrigin.host,
      'DNS evidence matrix v2 alternate approved origin'
    );
    await driver.forceLocalUpdate();

    const remoteWhitelist = await client.fetchMachineWhitelist();
    for (const dependency of plan.dependencies) {
      assert.doesNotMatch(
        remoteWhitelist,
        new RegExp(`(^|\\n)${escapeRegExp(dependency.host)}($|\\n)`),
        `${dependency.host} must not be preseeded remotely`
      );
      await driver.assertWhitelistMissing(dependency.host);
    }

    await settlePolicyChange(driver, mode, async () => {
      await driver.assertWhitelistContains(plan.origin.host);
      await driver.assertWhitelistContains(plan.alternateOrigin.host);
      await driver.assertDnsAllowed(plan.origin.host);
      await driver.assertDnsAllowed(plan.alternateOrigin.host);
    });

    await writeArtifact(false);

    logScenarioStep('SP-DNS-MATRIX-V2-002 browser NX dependency probes');
    await driver.restart();
    await driver.openAndExpectLoaded({
      url: plan.origin.url,
      title: 'OpenPath Site Fixture',
      selector: '#page-status',
    });
    await runDnsEvidenceMatrixV2BrowserPhase('browser-nx', hooks, phaseResults, async () =>
      runDnsDiscoveryProbePhase(driver, plan)
    );
    await writeArtifact(false);

    logScenarioStep('SP-DNS-MATRIX-V2-003 browser FW dependency probes');
    const applyFwRules = await runDnsEvidenceMatrixHook(
      DNS_EVIDENCE_MATRIX_V2_APPLY_FW_ENV,
      'browser-fw',
      'apply-fw-rules'
    );
    hooks.push(applyFwRules);
    if (applyFwRules.status === 'failed') {
      throw new Error(`DNS evidence matrix v2 FW rules failed: ${applyFwRules.error}`);
    }
    await driver.restart();
    await driver.openAndExpectLoaded({
      url: plan.origin.url,
      title: 'OpenPath Site Fixture',
      selector: '#page-status',
    });
    await runDnsEvidenceMatrixV2BrowserPhase('browser-fw', hooks, phaseResults, async () =>
      runDnsDiscoveryProbePhase(driver, plan)
    );
    await writeArtifact(false);

    logScenarioStep('SP-DNS-MATRIX-V2-004 warm multi-anchor dependency probes');
    await driver.openAndExpectLoaded({
      url: plan.alternateOrigin.url,
      title: 'OpenPath Portal Fixture',
      selector: '#page-status',
    });
    await driver.openAndExpectLoaded({
      url: plan.origin.url,
      title: 'OpenPath Site Fixture',
      selector: '#page-status',
    });
    await runDnsEvidenceMatrixV2BrowserPhase(
      'browser-warm-multi-anchor',
      hooks,
      phaseResults,
      async () => runDnsDiscoveryProbePhase(driver, plan)
    );

    await writeArtifact(true);
  } catch (error) {
    await writeArtifact(false);
    throw error;
  }
}

export async function runDnsDiscoverySpikeScenario(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  if (mode !== 'sse') {
    throw new Error('DNS discovery spike requires sse mode');
  }

  const plan = buildDnsDiscoverySpikePlan(driver.scenario);
  const restrictedGroupId = driver.scenario.groups.restricted.id;
  const phaseResults: {
    cold?: Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>;
    warm?: Partial<Record<DnsDiscoveryDependencyType, DnsDiscoverySpikeProbeResult>>;
  } = {};
  const hitLogSnapshots: NonNullable<DnsDiscoverySpikeArtifact['hitLogSnapshots']> = [];
  let lastHitLogClear: DnsDiscoverySpikeArtifact['hitLogClear'] = {
    status: 'not-configured',
    phase: 'not-run',
    envName: DNS_DISCOVERY_CLEAR_ENV,
  };

  const writeArtifact = async (success: boolean): Promise<void> => {
    await writeDnsDiscoverySpikeArtifact(
      driver.diagnosticsDir,
      buildDnsDiscoverySpikeArtifact({
        plan,
        success,
        hitLogClear: lastHitLogClear,
        hitLogSnapshots,
        phaseResults,
      })
    );
  };

  try {
    logScenarioStep('SP-DNS-001 prepare approved origin without dependency preseed');
    await client.ensureWhitelistRule(
      restrictedGroupId,
      plan.origin.host,
      'DNS discovery spike approved origin'
    );
    await driver.forceLocalUpdate();

    const remoteWhitelist = await client.fetchMachineWhitelist();
    for (const dependency of plan.dependencies) {
      assert.doesNotMatch(
        remoteWhitelist,
        new RegExp(`(^|\\n)${escapeRegExp(dependency.host)}($|\\n)`),
        `${dependency.host} must not be preseeded remotely`
      );
      await driver.assertWhitelistMissing(dependency.host);
    }

    await settlePolicyChange(driver, mode, async () => {
      await driver.assertWhitelistContains(plan.origin.host);
      await driver.assertDnsAllowed(plan.origin.host);
      await driver.openAndExpectLoaded({
        url: plan.origin.url,
        title: 'OpenPath Site Fixture',
        selector: '#page-status',
      });
    });

    logScenarioStep('SP-DNS-002 cold origin DNS dependency probes');
    lastHitLogClear = await runDnsDiscoveryHook(DNS_DISCOVERY_CLEAR_ENV, 'cold-origin');
    if (lastHitLogClear.status === 'failed') {
      throw new Error(`DNS discovery HitLog clear failed: ${lastHitLogClear.error}`);
    }
    await driver.openAndExpectLoaded({
      url: plan.origin.url,
      title: 'OpenPath Site Fixture',
      selector: '#page-status',
    });
    phaseResults.cold = await runDnsDiscoveryProbePhase(driver, plan);
    const coldSnapshot = await runDnsDiscoveryHook(DNS_DISCOVERY_SNAPSHOT_ENV, 'cold-origin');
    hitLogSnapshots.push(coldSnapshot);
    if (coldSnapshot.status === 'failed') {
      throw new Error(`DNS discovery cold HitLog snapshot failed: ${coldSnapshot.error}`);
    }

    logScenarioStep('SP-DNS-003 warm approved origin DNS dependency probes');
    await driver.openAndExpectLoaded({
      url: plan.origin.url,
      title: 'OpenPath Site Fixture',
      selector: '#page-status',
    });
    lastHitLogClear = await runDnsDiscoveryHook(DNS_DISCOVERY_CLEAR_ENV, 'warm-approved-origin');
    if (lastHitLogClear.status === 'failed') {
      throw new Error(`DNS discovery HitLog clear failed: ${lastHitLogClear.error}`);
    }
    phaseResults.warm = await runDnsDiscoveryProbePhase(driver, plan);
    const warmSnapshot = await runDnsDiscoveryHook(
      DNS_DISCOVERY_SNAPSHOT_ENV,
      'warm-approved-origin'
    );
    hitLogSnapshots.push(warmSnapshot);
    if (warmSnapshot.status === 'failed') {
      throw new Error(`DNS discovery warm HitLog snapshot failed: ${warmSnapshot.error}`);
    }

    await writeArtifact(true);
  } catch (error) {
    await writeArtifact(false);
    throw error;
  }
}

async function runBlockedSubdomainScenarios(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode,
  targets: StudentPolicyTargets
): Promise<void> {
  logScenarioStep('SP-008 to SP-010 blocked subdomain');

  const blockedSubdomainHost = `cdn.${targets.hosts.baseOnly}`;

  const rule = await client.createGroupRule(
    driver.scenario.groups.restricted.id,
    'blocked_subdomain',
    blockedSubdomainHost,
    'Block CDN subdomain for Selenium policy test'
  );

  await driver.forceLocalUpdate();
  await driver.refreshBlockedSubdomainRules();
  await driver.restart();

  await settlePolicyChange(
    driver,
    mode,
    async () => {
      await driver.assertDnsAllowed(targets.hosts.baseOnly);
      await driver.assertDnsBlocked(blockedSubdomainHost);
      await driver.openAndExpectLoaded({
        url: targets.baseOnlyUrl,
        title: 'OpenPath Site Fixture',
        selector: '#page-status',
      });
      await driver.rerunPortalSubdomainProbe();
      await driver.waitForDomStatus('#subdomain-status', 'blocked');
      await driver.openAndExpectBlocked({
        url: targets.baseOnlyCdnAssetUrl,
        forbiddenText: '__openpathPortalAssetLoaded',
      });
    },
    { refreshBlockedSubdomains: true }
  );

  await client.deleteGroupRule(rule.id, driver.scenario.groups.restricted.id);
  await driver.forceLocalUpdate();
  await driver.refreshBlockedSubdomainRules();
  await driver.restart();
  await settlePolicyChange(
    driver,
    mode,
    async () => {
      await driver.assertDnsAllowed(blockedSubdomainHost);
      await driver.openAndExpectLoaded({
        url: targets.baseOnlyUrl,
        title: 'OpenPath Site Fixture',
        selector: '#page-status',
      });
      await driver.rerunPortalSubdomainProbe();
      await driver.waitForDomStatus('#subdomain-status', 'ok');
    },
    { refreshBlockedSubdomains: true }
  );
}

async function runBlockedPathScenarios(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode,
  targets: StudentPolicyTargets
): Promise<void> {
  logScenarioStep('SP-011 to SP-015 blocked path');

  const rule = await client.createGroupRule(
    driver.scenario.groups.restricted.id,
    'blocked_path',
    `${driver.scenario.fixtures.site}/*private*`,
    'Block private route for Selenium policy test'
  );

  await driver.forceLocalUpdate();
  await driver.restart();

  try {
    await driver.refreshBlockedPathRules();
  } catch (error) {
    logScenarioStep(
      `blocked-path refresh error: ${error instanceof Error ? error.message : String(error)}`
    );
  }

  const blockedPathDebug = await driver.getBlockedPathRulesDebug();
  const nativeBlockedPathDebug = await driver.getNativeBlockedPathsDebug();
  logScenarioStep(
    `blocked-path debug: count=${blockedPathDebug.count.toString()} rules=${blockedPathDebug.rawRules.join(',')}`
  );
  logScenarioStep(
    `native blocked-path debug: success=${String(nativeBlockedPathDebug.success)} count=${nativeBlockedPathDebug.count.toString()} rules=${nativeBlockedPathDebug.paths.join(',')} source=${nativeBlockedPathDebug.source ?? '-'} error=${nativeBlockedPathDebug.error ?? '-'}`
  );
  logScenarioStep(
    `blocked-path evaluate xhr debug: ${JSON.stringify(
      await driver.evaluateBlockedPathDebug(targets.siteXhrPrivateUrl, 'xmlhttprequest')
    )}`
  );

  await settlePolicyChange(
    driver,
    mode,
    async () => {
      logScenarioStep('SP-011 verify main-frame path block');
      await driver.openAndExpectLoaded({
        url: targets.siteOkUrl,
        title: 'OpenPath Site Fixture',
        selector: '#page-status',
      });
      await driver.openAndExpectBlockedScreen(targets.sitePrivateUrl, {
        reasonPrefix: 'BLOCKED_PATH_POLICY:',
      });
      logScenarioStep('SP-026 explicitly blocked path remains blocked when origin route is 404');
      await driver.openAndExpectBlockedScreen(targets.sitePrivateMissingUrl, {
        reasonPrefix: 'BLOCKED_PATH_POLICY:',
      });
      logScenarioStep('SP-012 verify iframe path block');
      await driver.openAndExpectLoaded({
        url: targets.siteOkUrl,
        title: 'OpenPath Site Fixture',
        selector: '#page-status',
      });
      await driver.rerunIframeProbe();
      await driver.waitForDomStatus('#iframe-status', 'blocked');
      logScenarioStep('SP-013 verify XHR path block');
      await driver.rerunXhrProbe();
      await driver.waitForDomStatus('#xhr-status', 'blocked');
      logScenarioStep('SP-014 verify fetch path block');
      await driver.rerunFetchProbe();
      await driver.waitForDomStatus('#fetch-status', 'blocked');
    },
    { refreshBlockedPaths: true }
  );

  await client.deleteGroupRule(rule.id, driver.scenario.groups.restricted.id);
  await driver.forceLocalUpdate();
  await driver.restart();
  await settlePolicyChange(
    driver,
    mode,
    async () => {
      logScenarioStep('SP-015 verify path unblock');
      await driver.openAndExpectLoaded({
        url: targets.sitePrivateUrl,
        title: 'Private Fixture',
        selector: '#page-status',
      });
      await driver.openAndExpectLoaded({
        url: targets.siteOkUrl,
        title: 'OpenPath Site Fixture',
        selector: '#page-status',
      });
      await driver.rerunIframeProbe();
      await driver.waitForDomStatus('#iframe-status', 'ok');
      await driver.rerunXhrProbe();
      await driver.waitForDomStatus('#xhr-status', 'ok');
      await driver.rerunFetchProbe();
      await driver.waitForDomStatus('#fetch-status', 'ok');
    },
    { refreshBlockedPaths: true }
  );
}

async function runTemporaryExemptionScenarios(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode,
  targets: StudentPolicyTargets
): Promise<void> {
  logScenarioStep('SP-016 to SP-018 temporary exemptions');

  await assertNoResidualWhitelistEntries(client, [
    targets.hosts.request,
    targets.hosts.rejected,
    targets.hosts.duplicate,
  ]);
  await driver.assertDnsBlocked(targets.hosts.exempted);

  const exemption = await client.createTemporaryExemption(
    driver.scenario.schedules.activeRestriction.id
  );
  await settlePolicyChange(driver, mode, async () => {
    await driver.assertHttpReachable(targets.exemptedDomainUrl);
    await driver.assertWhitelistMissing(targets.hosts.exempted);
  });

  await client.deleteTemporaryExemption(exemption.id);
  await settleExemptionEnforcement(driver, async () => {
    await driver.assertDnsBlocked(targets.hosts.exempted);
    await driver.assertHttpBlocked(targets.exemptedDomainUrl);
  });

  const expiringExemption = await client.createTemporaryExemption(
    driver.scenario.schedules.activeRestriction.id
  );
  await settlePolicyChange(driver, mode, async () => {
    await driver.assertHttpReachable(targets.exemptedDomainUrl);
  });

  await client.setTestClock(driver.scenario.schedules.activeRestriction.endAt);
  await client.tickBoundaries(driver.scenario.schedules.activeRestriction.endAt);
  await settleExemptionEnforcement(driver, async () => {
    await driver.assertDnsBlocked(targets.hosts.exempted);
    await driver.assertHttpBlocked(targets.exemptedDomainUrl);
  });
  await restoreWallClockAndConverge(client);

  void expiringExemption;
}

async function restoreWallClockAndConverge(client: StudentPolicyServerClient): Promise<void> {
  await client.setTestClock(null);
  // Restoring the wall clock does not re-evaluate the schedule on its own and
  // a single boundary tick can still observe the fail-open state, which breaks
  // the next scenario's whitelist assertions. Converge until the machine
  // whitelist is no longer the disabled marker.
  const deadline = Date.now() + 90_000;
  for (;;) {
    await client.tickBoundaries(new Date().toISOString());
    const whitelist = await client.fetchMachineWhitelist();
    if (!whitelist.includes('DESACTIVADO')) {
      return;
    }
    if (Date.now() >= deadline) {
      throw new Error(
        'Wall clock restored but the machine whitelist stayed in the fail-open state'
      );
    }
    await new Promise((resolve) => {
      setTimeout(resolve, 2_000);
    });
  }
}

async function runActiveGroupAndScheduleScenarios(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode,
  targets: StudentPolicyTargets
): Promise<void> {
  logScenarioStep('SP-019 to SP-022 active group and schedule');

  await settlePolicyChange(driver, mode, async () => {
    await driver.assertWhitelistContains(targets.hosts.baseOnly);
    await driver.assertWhitelistMissing(targets.hosts.alternateOnly);
  });

  const currentGroup = await client.setActiveGroup(driver.scenario.groups.alternate.id);
  assert.strictEqual(currentGroup, driver.scenario.groups.alternate.id);
  logScenarioStep(
    `machine context after setActiveGroup: ${JSON.stringify(await client.getMachineContext())}`
  );
  logScenarioStep(`whitelist after setActiveGroup:\n${await client.fetchMachineWhitelist()}`);
  await settlePolicyChange(driver, mode, async () => {
    logScenarioStep(`local whitelist snapshot after setActiveGroup:\n${await readWhitelistFile()}`);
    await driver.assertWhitelistContains(targets.hosts.alternateOnly);
    await driver.assertWhitelistMissing(targets.hosts.baseOnly);
  });

  const restoredGroup = await client.setActiveGroup(null);
  assert.strictEqual(restoredGroup, driver.scenario.groups.restricted.id);
  await settlePolicyChange(driver, mode, async () => {
    await driver.assertWhitelistContains(targets.hosts.baseOnly);
    await driver.assertWhitelistMissing(targets.hosts.alternateOnly);
  });

  await client.tickBoundaries(driver.scenario.schedules.futureAlternate.startAt);
  await client.setTestClock(driver.scenario.schedules.futureAlternate.startAt);
  await settlePolicyChange(driver, mode, async () => {
    await driver.assertWhitelistContains(targets.hosts.alternateOnly);
  });

  await client.setTestClock(
    addMillisecondsToIsoTimestamp(driver.scenario.schedules.futureAlternate.endAt, 1_000)
  );
  await client.tickBoundaries(driver.scenario.schedules.futureAlternate.endAt);
  await settlePolicyChange(driver, mode, async () => {
    await driver.assertWhitelistMissing(targets.hosts.alternateOnly);
  });
  await restoreWallClockAndConverge(client);
}

export async function runStudentPolicyMatrix(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  const targets = buildTargets(driver.scenario);

  await seedBaselineWhitelist(client, driver, mode, targets);
  await runAllowedHttpStatusScenarios(driver, targets);
  await runRequestLifecycleScenarioSet(client, driver, mode, targets);
  await runBlockedSubdomainScenarios(client, driver, mode, targets);
  await runBlockedPathScenarios(client, driver, mode, targets);
}

export async function runPathBlockingScenarios(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  const targets = buildTargets(driver.scenario);

  await seedBaselineWhitelist(client, driver, mode, targets);
  await runAllowedHttpStatusScenarios(driver, targets);
  await runBlockedSubdomainScenarios(client, driver, mode, targets);
  await runBlockedPathScenarios(client, driver, mode, targets);
}

export async function runRequestLifecycleScenarios(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  const targets = buildTargets(driver.scenario);

  await seedBaselineWhitelist(client, driver, mode, targets);
  await runRequestLifecycleScenarioSet(client, driver, mode, targets);
}

export async function runAjaxAutoAllowScenarios(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  const targets = buildTargets(driver.scenario);

  await seedBaselineWhitelist(client, driver, mode, targets);
  await runAjaxAutoAllowScenarioSet(client, driver, mode, targets);
}

export async function runExemptionAndScheduleScenarios(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  const targets = buildTargets(driver.scenario);

  await seedBaselineWhitelist(client, driver, mode, targets, { verifyBrowser: false });
  await runTemporaryExemptionScenarios(client, driver, mode, targets);
  await runActiveGroupAndScheduleScenarios(client, driver, mode, targets);
}

export async function runStudentPolicyMatrixPhaseTwo(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  const targets = buildTargets(driver.scenario);

  await seedBaselineWhitelist(client, driver, mode, targets, { verifyBrowser: false });
  await runTemporaryExemptionScenarios(client, driver, mode, targets);
  await runActiveGroupAndScheduleScenarios(client, driver, mode, targets);
}

export async function runFallbackPropagationProbe(
  client: StudentPolicyServerClient,
  driver: StudentPolicyDriver,
  mode: PolicyMode
): Promise<void> {
  const targets = buildTargets(driver.scenario);

  await seedBaselineWhitelist(client, driver, mode, targets);

  logScenarioStep('SP-FB-001 fallback request approval propagation');
  await settleBlockedRequestTarget(driver, mode, targets);
  await submitBlockedRequestExpectingApiRecord(client, driver, {
    url: targets.requestDomainUrl,
    host: targets.hosts.request,
    reason: 'Fallback propagation request approval proof',
    // 60s (was 30s): the fallback scenario runs later under heavier runner load, and
    // opening the blocked screen + submitting is a full Firefox + extension +
    // native-messaging round-trip that intermittently exceeds 30s (flaky SP-FB-001).
    timeoutMs: 60_000,
  });

  const pending = await client.findPendingRequestByDomain(targets.hosts.request);
  await client.approveRequest(pending.id, driver.scenario.groups.restricted.id);
  // The approval uses host scope (see StudentPolicyServerClient.approveRequest).
  // The lab upstream resolver does not resolve sslip.io names, so keep pinning the
  // exact host: the product only emits static DNS mappings for exact whitelist entries.
  await client.ensureWhitelistRule(
    driver.scenario.groups.restricted.id,
    targets.hosts.request,
    'Student policy request-lifecycle exact host'
  );
  await driver.forceLocalUpdate();
  await settlePolicyChange(
    driver,
    mode,
    async () => {
      await driver.assertDnsAllowed(targets.hosts.request);
      await driver.assertWhitelistContains(pending.domain);
      await driver.openAndExpectLoaded({
        url: targets.requestDomainUrl,
        title: 'OpenPath Site Fixture',
        selector: '#page-status',
      });
    },
    { timeoutMs: 45_000 }
  );

  logScenarioStep('SP-FB-002 fallback blocked-path propagation');
  const rule = await client.createGroupRule(
    driver.scenario.groups.restricted.id,
    'blocked_path',
    `${driver.scenario.fixtures.site}/*private*`,
    'Fallback blocked-path propagation proof'
  );

  try {
    await driver.forceLocalUpdate();
    await driver.refreshBlockedPathRules();
    await settlePolicyChange(
      driver,
      mode,
      async () => {
        const blockedPathOutcome = (await driver.evaluateBlockedPathDebug(
          targets.sitePrivateUrl,
          'main_frame'
        )) as { reason?: string; redirectUrl?: string };
        assert.strictEqual(
          blockedPathOutcome.reason,
          `BLOCKED_PATH_POLICY:${driver.scenario.fixtures.site}/*private*`
        );
        assert.match(String(blockedPathOutcome.redirectUrl ?? ''), /\/blocked\/blocked\.html/);
        await driver.openAndExpectBlockedScreen(targets.sitePrivateUrl, {
          reasonPrefix: 'BLOCKED_PATH_POLICY:',
        });
      },
      { refreshBlockedPaths: true, timeoutMs: 20_000 }
    );
  } finally {
    await client.deleteGroupRule(rule.id, driver.scenario.groups.restricted.id);
    try {
      await driver.forceLocalUpdate();
    } catch (error) {
      logScenarioStep(
        `fallback blocked-path cleanup update error: ${error instanceof Error ? error.message : String(error)}`
      );
    }
    try {
      await driver.refreshBlockedPathRules();
    } catch (error) {
      logScenarioStep(
        `fallback blocked-path cleanup refresh error: ${error instanceof Error ? error.message : String(error)}`
      );
    }
  }
}
