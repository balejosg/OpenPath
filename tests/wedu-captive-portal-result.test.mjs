import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';

import { assertWeduCaptivePortalResult } from '../scripts/assert-wedu-captive-portal-result.mjs';

const validatorPath = fileURLToPath(
  new URL('../scripts/assert-wedu-captive-portal-result.mjs', import.meta.url)
);

function writeJsonFile(artifactDir, name, payload, { bom = false } = {}) {
  const content = JSON.stringify(payload, null, 2);
  writeFileSync(join(artifactDir, name), `${bom ? '\uFEFF' : ''}${content}`);
}

function makeArtifactDir(files = {}) {
  const artifactDir = mkdtempSync(join(tmpdir(), 'wedu-result-'));
  for (const [name, payload] of Object.entries(files)) {
    writeJsonFile(artifactDir, name, payload);
  }
  return artifactDir;
}

function baseResult(overrides = {}) {
  return {
    success: true,
    profile: 'captive-portal-wedu-lab',
    evidenceLevel: 'wedu-lab-direct-runner',
    schemaVersion: 2,
    dnsEngine: 'acrylic',
    labNetwork: {
      labNetworkVerified: true,
    },
    targetPlatformSymptomCleared: true,
    configuredUpstreamResolvesPortalHost: false,
    browserBeforePath: 'wedu-lab-browser-before.json',
    browserAfterAuthPath: 'wedu-lab-browser-post-auth.json',
    bootstrapHosts: [],
    observedRuntimeHosts: [],
    pendingRuntimeHosts: [],
    discoveryTruncated: false,
    fallbackMode: 'none',
    gatewayAuthenticated: {
      success: true,
    },
    postAuthMarkerNeverPresent: true,
    postAuthExternalNetworkOpen: true,
    postAuthPortalHostStillNetworkOnly: true,
    splitDnsProtected: {
      portalResolvesInProtectedMode: true,
      markerNeverPresent: true,
      blockedDomainStillBlocked: true,
      splitTopologyActive: true,
      primaryServerAddress: '8.8.8.8',
      tertiaryServerAddress: '10.77.0.53',
    },
    openPathProtectionAfter: {
      protectedModeRestored: true,
    },
    ...overrides,
  };
}

function discoveredHostResult(overrides = {}) {
  return baseResult({
    bootstrapHosts: ['nce.wedu.comunidad.madrid'],
    redirectHosts: ['wlogin.wedu-lab.test'],
    resourceHosts: ['assets.wedu-lab.test', 'cdn.wedu-lab.test', 'auth.wedu-lab.test'],
    observedRuntimeHosts: ['assets.wedu-lab.test', 'cdn.wedu-lab.test', 'auth.wedu-lab.test'],
    ...overrides,
  });
}

function browserBefore(overrides = {}) {
  return {
    portalDetected: true,
    ...overrides,
  };
}

function browserAfter(overrides = {}) {
  return {
    portalMarkerAbsent: true,
    externalNavigationFunctional: true,
    failureKind: 'none',
    ...overrides,
  };
}

function postAuthDns(overrides = {}) {
  return {
    capturedAt: '2026-05-28T00:00:00.000Z',
    resolverServer: '127.0.0.1',
    queries: [
      {
        domain: 'www.msftconnecttest.com',
        success: true,
        addresses: ['13.107.4.52'],
        error: '',
      },
    ],
    adapters: [
      {
        interfaceAlias: 'Ethernet',
        dnsServers: ['127.0.0.1'],
      },
    ],
    ...overrides,
  };
}

function networkAfter(overrides = {}) {
  return {
    capturedAt: '2026-05-28T00:00:05.000Z',
    adapters: [
      {
        interfaceAlias: 'Ethernet',
        interfaceIndex: 8,
        ipv4Addresses: ['10.77.0.50'],
        ipv4DefaultGateway: ['10.77.0.1'],
        dnsServers: ['127.0.0.1'],
      },
    ],
    acrylic: {
      configPath: 'C:\\Acrylic DNS Proxy\\AcrylicConfiguration.ini',
      configRead: true,
      primaryServerAddress: '10.77.0.1',
      secondaryServerAddress: '1.1.1.1',
      serverAddresses: ['10.77.0.1', '1.1.1.1'],
      error: '',
    },
    ...overrides,
  };
}

function openPathProtectionAfter(overrides = {}) {
  return {
    blockedDomain: 'this-should-be-blocked-test-12345.com',
    blockedByOpenPath: true,
    blockedError: '',
    allowedDomain: 'www.msftconnecttest.com',
    allowedDomainFunctional: true,
    allowedError: '',
    protectedModeRestored: true,
    server: '127.0.0.1',
    adapterLocalDnsRestored: true,
    adaptersUsingLocalDns: ['Ethernet'],
    dnsEngine: 'acrylic',
    dnsEngineServing: true,
    dnsEnginePolicyMode: '',
    acrylicHostsReadable: true,
    acrylicPrimaryServerAddress: '10.77.0.1',
    acrylicSecondaryServerAddress: '1.1.1.1',
    acrylicNxWildcardPresent: true,
    acrylicCaptivePortalSectionPresent: false,
    ...overrides,
  };
}

function targetPlatformFiles(overrides = {}) {
  return {
    'wedu-lab-browser-post-auth.json': browserAfter(overrides.browserAfter),
    'wedu-lab-dns-post-auth.json': postAuthDns(overrides.postAuthDns),
    'wedu-lab-network-after.json': networkAfter(overrides.networkAfter),
    'wedu-lab-openpath-protection-after.json': openPathProtectionAfter(
      overrides.openPathProtectionAfter
    ),
  };
}

describe('WEDU captive portal result validator', () => {
  test('defaults to lab-direct and accepts evidence without schemaVersion or target platform clearance', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': baseResult({
        schemaVersion: undefined,
        targetPlatformSymptomCleared: false,
      }),
      'wedu-lab-browser-before.json': browserBefore(),
    });

    assert.doesNotThrow(() => assertWeduCaptivePortalResult({ artifactDir }));
  });

  test('rejects lab-direct evidence when required result fields are missing', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': baseResult({
        openPathProtectionAfter: { protectedModeRestored: false },
      }),
      'wedu-lab-browser-before.json': browserBefore(),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'lab-direct' }),
      /openPathProtectionAfter\.protectedModeRestored/
    );
  });

  test('rejects lab-direct evidence when the portal was not detected', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': baseResult({
        targetPlatformSymptomCleared: false,
      }),
      'wedu-lab-browser-before.json': browserBefore({ portalDetected: false }),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'lab-direct' }),
      /portalDetected/
    );
  });

  test('rejects lab-direct artifacts in target-platform mode', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': baseResult({
        targetPlatformSymptomCleared: false,
      }),
      'wedu-lab-browser-before.json': browserBefore(),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /targetPlatformSymptomCleared/
    );
  });

  test('accepts target-platform evidence with post-auth browser proof', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles(),
    });

    assert.doesNotThrow(() =>
      assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' })
    );
  });

  test('accepts target-platform evidence without dynamic discovery diagnostics', () => {
    const declaredHostResult = baseResult({
      bootstrapHosts: ['nce.wedu.comunidad.madrid'],
      redirectHosts: [],
      resourceHosts: [],
      observedRuntimeHosts: [],
      pendingRuntimeHosts: ['assets.wedu-lab.test'],
      discoveryTruncated: true,
    });

    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': declaredHostResult,
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles(),
    });

    assert.doesNotThrow(() =>
      assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' })
    );
  });

  test('accepts target-platform evidence with dynamic hosts retained as diagnostics', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult({
        bootstrapHosts: [
          'nce.wedu.comunidad.madrid',
          'wlogin.wedu-lab.test',
          'assets.wedu-lab.test',
        ],
      }),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles(),
    });

    assert.doesNotThrow(() =>
      assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' })
    );
  });

  test('accepts Windows JSON artifacts with a UTF-8 BOM', () => {
    const artifactDir = makeArtifactDir();
    writeJsonFile(
      artifactDir,
      'direct-captive-portal-wedu-lab-result.json',
      discoveredHostResult(),
      {
        bom: true,
      }
    );
    writeJsonFile(artifactDir, 'wedu-lab-browser-before.json', browserBefore(), { bom: true });
    writeJsonFile(artifactDir, 'wedu-lab-browser-post-auth.json', browserAfter(), { bom: true });
    writeJsonFile(artifactDir, 'wedu-lab-dns-post-auth.json', postAuthDns(), { bom: true });
    writeJsonFile(artifactDir, 'wedu-lab-network-after.json', networkAfter(), { bom: true });
    writeJsonFile(
      artifactDir,
      'wedu-lab-openpath-protection-after.json',
      openPathProtectionAfter(),
      { bom: true }
    );

    assert.doesNotThrow(() =>
      assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' })
    );
  });

  test('accepts target-platform evidence with harness post-auth field names', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles({
        browserAfter: {
          portalMarkerAbsent: true,
          postAuthBrowserNavigationVerified: true,
          postAuthFailureKind: 'none',
        },
      }),
    });

    assert.doesNotThrow(() =>
      assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' })
    );
  });

  test('rejects target-platform evidence when post-auth navigation failed', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles({
        browserAfter: {
          externalNavigationFunctional: false,
          failureKind: 'navigation-failed',
        },
      }),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /externalNavigationFunctional/
    );
  });

  test('rejects target-platform evidence without standalone protection-after artifact', () => {
    const files = targetPlatformFiles();
    delete files['wedu-lab-openpath-protection-after.json'];
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...files,
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /wedu-lab-openpath-protection-after\.json/
    );
  });

  test('rejects target-platform evidence when post-auth protection is not restored', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles({
        openPathProtectionAfter: {
          blockedByOpenPath: false,
          protectedModeRestored: false,
        },
      }),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /wedu-lab-openpath-protection-after\.json blockedByOpenPath/
    );
  });

  test('rejects target-platform evidence when the post-auth protection artifact does not prove local loopback DNS', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles({
        openPathProtectionAfter: {
          server: '10.77.0.1',
          adapterLocalDnsRestored: false,
          adaptersUsingLocalDns: [],
        },
      }),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /wedu-lab-openpath-protection-after\.json server/
    );
  });

  test('rejects target-platform evidence when the post-auth protection artifact omits local adapter proof', () => {
    const protection = openPathProtectionAfter();
    delete protection.adapterLocalDnsRestored;
    const files = targetPlatformFiles();
    files['wedu-lab-openpath-protection-after.json'] = protection;
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...files,
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /wedu-lab-openpath-protection-after\.json adapterLocalDnsRestored/
    );
  });

  test('rejects target-platform evidence when the post-auth Acrylic proof is incomplete', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles({
        openPathProtectionAfter: {
          acrylicNxWildcardPresent: true,
          acrylicCaptivePortalSectionPresent: true,
        },
      }),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /wedu-lab-openpath-protection-after\.json acrylicCaptivePortalSectionPresent/
    );
  });

  test('rejects target-platform evidence without useful post-auth DNS queries', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles({
        postAuthDns: {
          queries: [],
        },
      }),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /wedu-lab-dns-post-auth\.json queries/
    );
  });

  test('rejects target-platform evidence without post-auth local resolver adapter content', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles({
        postAuthDns: {
          adapters: [{ interfaceAlias: 'Ethernet', dnsServers: ['10.77.0.1'] }],
        },
      }),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /wedu-lab-dns-post-auth\.json adapters must include local DNS server 127\.0\.0\.1/
    );
  });

  test('rejects target-platform evidence without a post-auth network snapshot using local DNS', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult(),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles({
        networkAfter: {
          adapters: [{ interfaceAlias: 'Ethernet', dnsServers: ['10.77.0.1'] }],
        },
      }),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /wedu-lab-network-after\.json adapters must include local DNS server 127\.0\.0\.1/
    );
  });

  test('rejects target-platform evidence when the portal does not resolve in protected mode via split DNS', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult({
        splitDnsProtected: {
          ...baseResult().splitDnsProtected,
          portalResolvesInProtectedMode: false,
        },
      }),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles(),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /splitDnsProtected\.portalResolvesInProtectedMode/
    );
  });

  test('rejects target-platform evidence when the watchdog entered portal mode during a split-DNS cycle', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult({
        splitDnsProtected: {
          ...baseResult().splitDnsProtected,
          markerNeverPresent: false,
        },
      }),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles(),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /splitDnsProtected\.markerNeverPresent/
    );
  });

  test('rejects target-platform evidence when the split topology is not active (limited mode, not split DNS)', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult({
        splitDnsProtected: {
          ...baseResult().splitDnsProtected,
          splitTopologyActive: false,
          primaryServerAddress: '10.77.0.53',
        },
      }),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles(),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /splitDnsProtected\.splitTopologyActive/
    );
  });

  test('rejects target-platform evidence when a captive-portal marker appeared post-auth', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': discoveredHostResult({
        postAuthMarkerNeverPresent: false,
      }),
      'wedu-lab-browser-before.json': browserBefore(),
      ...targetPlatformFiles(),
    });

    assert.throws(
      () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode: 'target-platform' }),
      /postAuthMarkerNeverPresent/
    );
  });
});

// What the harness writes on openpathd: Acrylic is stopped, so its old files say nothing.
function openPathdProtectionAfter(overrides = {}) {
  return openPathProtectionAfter({
    dnsEngine: 'openpathd',
    dnsEnginePolicyMode: 'Protected',
    acrylicHostsReadable: false,
    ...overrides,
  });
}

function assertLab({ result = {}, protection, dnsEngine, evidenceMode = 'target-platform' }) {
  const files = targetPlatformFiles();
  if (protection) {
    files['wedu-lab-openpath-protection-after.json'] = protection;
  }
  const artifactDir = makeArtifactDir({
    'direct-captive-portal-wedu-lab-result.json': baseResult(result),
    'wedu-lab-browser-before.json': browserBefore(),
    ...files,
  });
  return () => assertWeduCaptivePortalResult({ artifactDir, evidenceMode, dnsEngine });
}

describe('WEDU captive portal result validator: DNS engine', () => {
  for (const evidenceMode of ['lab-direct', 'target-platform']) {
    test(`rejects ${evidenceMode} evidence that does not say which engine it ran on`, () => {
      assert.throws(
        assertLab({ result: { dnsEngine: undefined }, evidenceMode }),
        /validation failed: dnsEngine/
      );
      assert.throws(
        assertLab({ result: { dnsEngine: '' }, evidenceMode }),
        /validation failed: dnsEngine/
      );
    });
  }

  test('rejects a run on another engine than the one that was asked for', () => {
    assert.doesNotThrow(assertLab({ dnsEngine: 'acrylic' }));
    assert.throws(assertLab({ dnsEngine: 'openpathd' }), /dnsEngine must be openpathd/);
  });

  test('accepts openpathd that serves the protected policy', () => {
    assert.doesNotThrow(
      assertLab({
        result: { dnsEngine: 'openpathd' },
        protection: openPathdProtectionAfter(),
        dnsEngine: 'openpathd',
      })
    );
    assert.doesNotThrow(
      assertLab({
        result: { dnsEngine: 'openpathd' },
        protection: openPathdProtectionAfter({ dnsEnginePolicyMode: 'StaleFailsafe' }),
      })
    );
  });

  for (const policyMode of ['FailOpen', 'CaptivePortalLimited', 'protected', '']) {
    test(`rejects openpathd whose policy mode is "${policyMode}"`, () => {
      assert.throws(
        assertLab({
          result: { dnsEngine: 'openpathd' },
          protection: openPathdProtectionAfter({ dnsEnginePolicyMode: policyMode }),
        }),
        /wedu-lab-openpath-protection-after\.json dnsEnginePolicyMode/
      );
    });
  }

  for (const engine of ['acrylic', 'openpathd']) {
    const protection = engine === 'acrylic' ? openPathProtectionAfter : openPathdProtectionAfter;

    test(`rejects ${engine} without evidence that it serves`, () => {
      for (const dnsEngineServing of [false, undefined]) {
        assert.throws(
          assertLab({
            result: { dnsEngine: engine },
            protection: protection({ dnsEngineServing }),
          }),
          /wedu-lab-openpath-protection-after\.json dnsEngineServing/
        );
      }
    });

    test(`rejects a protection artifact of ${engine} with another engine than the result`, () => {
      const other = engine === 'acrylic' ? 'openpathd' : 'acrylic';
      assert.throws(
        assertLab({ result: { dnsEngine: other }, protection: protection() }),
        /wedu-lab-openpath-protection-after\.json dnsEngine/
      );
    });
  }

  test('rejects Acrylic whose hosts file was not read, whatever openpathd published', () => {
    assert.throws(
      assertLab({
        protection: openPathProtectionAfter({
          acrylicHostsReadable: false,
          dnsEnginePolicyMode: 'Protected',
        }),
      }),
      /wedu-lab-openpath-protection-after\.json acrylicHostsReadable/
    );
  });

  test('rejects openpathd that is not serving although the old Acrylic hosts file looks right', () => {
    assert.throws(
      assertLab({
        result: { dnsEngine: 'openpathd' },
        protection: openPathdProtectionAfter({
          dnsEngineServing: false,
          dnsEnginePolicyMode: '',
          acrylicHostsReadable: true,
          acrylicCaptivePortalSectionPresent: false,
        }),
      }),
      /wedu-lab-openpath-protection-after\.json dnsEngineServing/
    );
  });

  test('takes the asked engine from the command line', () => {
    const artifactDir = makeArtifactDir({
      'direct-captive-portal-wedu-lab-result.json': baseResult(),
      'wedu-lab-browser-before.json': browserBefore(),
    });
    const run = (...args) =>
      spawnSync(process.execPath, [validatorPath, artifactDir, ...args], { encoding: 'utf8' });

    assert.equal(run('--dns-engine', 'acrylic').status, 0);
    const mismatch = run('--dns-engine=openpathd');
    assert.equal(mismatch.status, 1);
    assert.match(mismatch.stderr, /dnsEngine must be openpathd/);
    const unknown = run('--dns-engine', 'dnsmasq');
    assert.equal(unknown.status, 1);
    assert.match(unknown.stderr, /--dns-engine must be one of/);
  });
});
