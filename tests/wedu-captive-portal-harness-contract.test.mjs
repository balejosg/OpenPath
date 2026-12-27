import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const harness = readFileSync('tests/e2e/ci/run-windows-captive-portal-wedu-lab.ps1', 'utf8');
const navigationHarness = readFileSync(
  'tests/e2e/ci/run-windows-captive-portal-navigation.ps1',
  'utf8'
);

function readSource(path) {
  return readFileSync(path, 'utf8');
}

function sourceBetween(content, startMarker, endMarker) {
  const start = content.indexOf(startMarker);
  assert.notEqual(start, -1, `Expected source marker ${startMarker}`);
  const end = content.indexOf(endMarker, start + startMarker.length);
  assert.notEqual(end, -1, `Expected source marker ${endMarker}`);
  return content.slice(start, end);
}

test('CI geckodriver probes temporarily relax only Firefox remote automation locks and restore original cfg bytes', () => {
  for (const script of [navigationHarness, harness]) {
    assert.match(script, /\[System\.IO\.File\]::ReadAllBytes\(\$mozillaCfgPath\)/);
    assert.match(script, /\[System\.IO\.File\]::WriteAllBytes\(\$mozillaCfgPath,/);
    assert.match(
      script,
      /\$_ -notmatch '\^\\s\*lockPref\\\("remote\\\.\(policy\\\.disabled\|active-protocols\)"/
    );
    assert.match(
      script,
      /function Exit-(?:OpenPath|Wedu)TestFirefoxRemoteAutomation[\s\S]*?\[System\.IO\.File\]::WriteAllBytes\(\$State\.Path, \$State\.OriginalBytes\)/
    );
    assert.match(
      script,
      /finally \{[\s\S]*?Exit-(?:OpenPath|Wedu)TestFirefoxRemoteAutomation -State \$remoteAutomationState[\s\S]*?\n {4}\}/
    );
  }
  assert.match(harness, /Enter-WeduTestFirefoxRemoteAutomation -FirefoxPath \$firefoxPath/);
  assert.equal(
    (harness.match(/Enter-WeduTestFirefoxRemoteAutomation -FirefoxPath \$firefoxPath/g) ?? [])
      .length,
    2,
    'both WEDU browser probes must relax the remote automation locks'
  );
  assert.match(
    navigationHarness,
    /Enter-OpenPathTestFirefoxRemoteAutomation -FirefoxPath \$FirefoxPath/
  );
});

test('WEDU lab proves the watchdog never enters captive-portal mode under split DNS', () => {
  // Stage C2: the agent suppresses autonomous limited/passthrough entry when
  // permanent split DNS is active. The harness must prove this by running the
  // watchdog N times and asserting the marker never appears.
  assert.match(harness, /function Invoke-WeduSplitDnsProtectedCheck/);
  // Authentication must remain the browser login (production-faithful); the
  // harness must never flip the gateway through the control endpoint.
  assert.doesNotMatch(harness, /Invoke-GatewayControl[\s\S]*gateway-authenticated/);
  assert.match(harness, /via = 'browser-login'/);

  // Obsolete functions must not be present.
  assert.doesNotMatch(harness, /function Invoke-WeduWatchdogUntilLimited/);
  assert.doesNotMatch(harness, /function Invoke-WeduWatchdogUntilProtectedRestored/);

  const successExpression = harness.match(/\$success\s*=\s*\[bool\]\(([\s\S]*?)\n\s*\)/)?.[1] ?? '';
  assert.match(successExpression, /splitDnsProtected\.markerNeverPresent/);
  assert.match(successExpression, /postAuthMarkerNeverPresent/);
  assert.doesNotMatch(successExpression, /autonomousExit/);
  assert.doesNotMatch(successExpression, /limitedModeReady/);
  assert.doesNotMatch(successExpression, /activeMarkerMode/);
});

test('WEDU network assertion accepts lab DNS through local Acrylic resolver', () => {
  assert.match(harness, /function Get-WeduAcrylicDnsSnapshot/);
  assert.match(harness, /acrylic = Get-WeduAcrylicDnsSnapshot/);

  const assertion = harness.match(
    /function Assert-WeduLabNetwork \{[\s\S]*?\n\}\n\nfunction Invoke-GatewayControl/
  );

  assert.ok(assertion, 'Assert-WeduLabNetwork function exists');
  assert.match(assertion[0], /\$adapterDnsMatches/);
  assert.match(assertion[0], /\$acrylicDnsMatches/);
  assert.match(assertion[0], /\$server -eq '127\.0\.0\.1'/);
  assert.match(
    assertion[0],
    /\$adapterDnsMatches\.Count -eq 0 -and \$acrylicDnsMatches\.Count -eq 0/
  );
});

test('WEDU lab proves split-DNS protected resolution before any portal-mode phase', () => {
  assert.match(harness, /function Invoke-WeduSplitDnsProtectedCheck/);
  const splitCallIndex = harness.indexOf('$splitDnsProtected = Invoke-WeduSplitDnsProtectedCheck');
  assert.ok(splitCallIndex !== -1, 'split-DNS protected check exists');

  const successExpression = harness.match(/\$success\s*=\s*\[bool\]\(([\s\S]*?)\n\s*\)/)?.[1] ?? '';
  assert.match(successExpression, /splitDnsProtected\.portalResolvesInProtectedMode/);
  assert.match(successExpression, /splitDnsProtected\.markerNeverPresent/);
});

test('WEDU lab quiesces pre-existing OpenPath task writers before its proof', () => {
  assert.match(harness, /function Stop-WeduConcurrentOpenPathTasks/);
  const quiesceBody =
    harness.match(/function Stop-WeduConcurrentOpenPathTasks[\s\S]*?\n}\n\nfunction /)?.[0] ?? '';

  for (const taskName of [
    'OpenPath-Update',
    'OpenPath-RuntimeDependencyApply',
    'OpenPath-CaptivePortalRecovery',
    'OpenPath-Startup',
    'OpenPath-SSE',
    'OpenPath-AgentUpdate',
  ]) {
    assert.match(quiesceBody, new RegExp(taskName));
  }
  assert.match(quiesceBody, /Disable-ScheduledTask/);
  assert.match(quiesceBody, /Stop-ScheduledTask/);
  assert.match(quiesceBody, /Get-CimInstance[\s\S]*Win32_Process/);
  assert.match(quiesceBody, /Stop-Process/);
  assert.match(quiesceBody, /Test-DNSHealth\.ps1/);
  assert.doesNotMatch(quiesceBody, /KeepWatchdog/);
  assert.match(harness, /Stop-WeduConcurrentOpenPathTasks/);
  assert.doesNotMatch(harness, /Stop-WeduConcurrentOpenPathTasks -KeepWatchdog/);
  assert.match(harness, /Enable-ScheduledTask -TaskName \$script:WatchdogTaskName/);
  const protectedCheckBody =
    harness.match(/function Invoke-WeduSplitDnsProtectedCheck[\s\S]*?\n}\n\nfunction /)?.[0] ?? '';
  assert.match(protectedCheckBody, /finally[\s\S]*Stop-WeduConcurrentOpenPathTasks/);
  assert.match(protectedCheckBody, /Enable-ScheduledTask -TaskName \$script:WatchdogTaskName/);
  assert.match(protectedCheckBody, /Enable-ScheduledTask -TaskName 'OpenPath-SSE'/);
  assert.doesNotMatch(protectedCheckBody, /Enable-ScheduledTask -TaskName 'OpenPath-Update'/);
});

test('captive portal evidence contract keeps discovery diagnostic-only', () => {
  const module = readSource('windows/lib/CaptivePortal.psm1');
  const diagnosticsModule = readSource(
    'windows/lib/internal/CaptivePortal.DiagnosticsDiscovery.ps1'
  );
  // NativeHost.Actions.ps1 is a thin loader; captive-portal actions live in this sub-file.
  const nativeHostActions = readSource('windows/lib/internal/NativeHost.Actions.CaptivePortal.ps1');
  const limitedModeBody = sourceBetween(
    module,
    'function Enable-OpenPathCaptivePortalLimitedMode',
    'function New-OpenPathLimitedCaptivePortalHostsDefinition'
  );
  const limitedModeReadyExpression =
    limitedModeBody.match(/\$limitedModeReady\s*=\s*([^\n]+)/)?.[1] ?? '';
  const recentSuccessBody = sourceBetween(
    nativeHostActions,
    'function Test-NativeHostRecentCaptivePortalSuccessEligible',
    'function Invoke-NativeHostCaptivePortalRecoveryAction'
  );
  const successExpression = harness.match(/\$success\s*=\s*\[bool\]\(([\s\S]*?)\n\s*\)/)?.[1] ?? '';
  const exportBody = sourceBetween(module, 'Export-ModuleMember -Function @(', ')');

  assert.match(
    module,
    /\. \(Join-Path \$PSScriptRoot 'internal\\CaptivePortal\.DiagnosticsDiscovery\.ps1'\)/
  );
  assert.doesNotMatch(
    module,
    /^function Get-OpenPathCaptivePortalDynamicHosts\b/m,
    'diagnostics discovery implementation should live in the internal module'
  );
  assert.match(diagnosticsModule, /^function Get-OpenPathCaptivePortalDynamicHosts\b/m);
  assert.match(diagnosticsModule, /^function Get-OpenPathCaptivePortalEvidenceContract\b/m);
  assert.match(exportBody, /'Get-OpenPathCaptivePortalDynamicHosts'/);
  assert.doesNotMatch(exportBody, /Get-OpenPathCaptivePortalEvidenceContract/);

  for (const category of ['productGate', 'postAuthGate', 'diagnosticOnly', 'compatibility']) {
    assert.match(diagnosticsModule, new RegExp(`${category}\\s*=`));
  }

  for (const field of [
    'observedRuntimeHosts',
    'pendingRuntimeHosts',
    'discoveryTruncated',
    'redirectHosts',
    'resourceHosts',
  ]) {
    assert.match(
      diagnosticsModule,
      new RegExp(`diagnosticOnly[\\s\\S]*'${field}'`),
      `${field} must be documented as diagnostic-only`
    );
    assert.doesNotMatch(
      limitedModeReadyExpression,
      new RegExp(field),
      `${field} must not decide limited-mode readiness`
    );
    assert.doesNotMatch(
      successExpression,
      new RegExp(field, 'i'),
      `${field} must not decide WEDU lab success`
    );
    assert.doesNotMatch(
      recentSuccessBody,
      new RegExp(field, 'i'),
      `${field} must not decide RecentSuccess`
    );
    assert.match(harness, new RegExp(`${field}\\s*=`), `${field} must remain diagnostic output`);
  }

  assert.doesNotMatch(limitedModeBody, /Get-OpenPathCaptivePortalDynamicHosts/);
  assert.equal(
    limitedModeReadyExpression,
    '($declaredRecoveryHostsApplied -and $configuredCaptivePortalDomainsApplied)'
  );
});
