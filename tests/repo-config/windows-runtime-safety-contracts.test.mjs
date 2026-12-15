import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';

function read(path) {
  return readFileSync(path, 'utf8');
}

test('runtime discovery module exists and exposes the closed baseline contract', () => {
  const path = 'windows/lib/AppControl.WindowsRuntime.psm1';
  assert.ok(existsSync(path), `${path} is required`);
  const module = read(path);
  for (const symbol of [
    'Get-OpenPathWindowsRuntimeBaseline',
    'Test-OpenPathWindowsRuntimeBaseline',
    'Get-OpenPathWindowsRuntimePackageIdentity',
    'Resolve-OpenPathWindowsRuntimeDependencies',
  ]) {
    assert.match(module, new RegExp(`function\\s+${symbol.replaceAll('-', '\\-')}`));
  }
  assert.match(module, /Get-AppxPackage\s+-AllUsers/);
  assert.match(module, /AppLockerFileInformation/);
  assert.match(module, /SchemaVersion/);
  assert.match(module, /SystemApps/);
  assert.match(module, /ImmersiveControlPanel/);
});

test('AppControl uses exact package identities and does not reintroduce partial publisher wildcards', () => {
  const module = read('windows/lib/AppControl.psm1');
  const runtime = read('windows/lib/AppControl.WindowsRuntime.psm1');
  assert.match(module, /StrictApplicationAllowlist/);
  assert.match(module, /ApprovedApplicationPublishersByCollection/);
  assert.match(runtime, /Get-OpenPathWindowsRuntimePackageIdentity/);
  assert.match(runtime, /appcontrol_publisher_identity_invalid/);
  assert.match(runtime, /Contains\('\*'\)/);
  assert.doesNotMatch(runtime, /PublisherName=['"]\*['"][^\n]+ProductName=['"]\*['"]/);
});

test('transaction module defines serialized states and protected snapshots', () => {
  const path = 'windows/lib/AppControl.Transaction.psm1';
  assert.ok(existsSync(path), `${path} is required`);
  const module = read(path);
  for (const state of [
    'prepared',
    'apply-attempted',
    'applied',
    'validated',
    'committed',
    'rollback-attempted',
    'rolled-back',
    'recovery-required',
  ]) {
    assert.match(module, new RegExp(state.replace('-', '\\-')));
  }
  for (const file of ['before-local.xml', 'before-effective.xml', 'candidate.xml', 'state.json']) {
    assert.match(module, new RegExp(file.replace('.', '\\.')));
  }
});

test('release workflow contains an individual Windows Desktop Survival requirement before publication', () => {
  const workflow = read('.github/workflows/release-scripts.yml');
  assert.match(workflow, /Windows Desktop Survival/);
  assert.match(workflow, /validate-windows-desktop-survival-evidence\.mjs/);
  assert.match(workflow, /needs:[\s\S]*windows-desktop-survival/);
});

test('desktop harness is controller-only and existing installer lanes can preserve state', () => {
  const harness = read('tests/e2e/ci/run-windows-desktop-survival.ps1');
  const exeLane = read('tests/e2e/ci/run-windows-offline-installer-exe.ps1');
  const httpLane = read('tests/e2e/ci/run-windows-personalized-offline-installer-e2e.ps1');
  assert.match(harness, /BLOCKED_PLATFORM_VALIDATION/);
  assert.match(harness, /DisposableWindowsTarget\.psm1/);
  assert.doesNotMatch(harness, /Set-AppLockerPolicy|Restart-Computer/);
  assert.match(exeLane, /PreserveInstallation/);
  assert.match(httpLane, /PreserveInstallation/);
});

test('cancelled desktop-survival runs release only their own lab lock', () => {
  const workflow = read('.github/workflows/release-scripts.yml');
  assert.match(workflow, /Release lab lock on cancellation/);
  assert.match(workflow, /if: cancelled\(\)/);
  assert.match(workflow, /proxmox-disposable-windows-release-lock\.ps1/);
  const release = read('tests/e2e/ci/controllers/proxmox-disposable-windows-release-lock.ps1');
  assert.match(release, /Invoke-OpenPathProxmoxLabLockRelease/);
  const module = read('tests/e2e/ci/controllers/ProxmoxWindowsLab.psm1');
  assert.match(module, /function Invoke-OpenPathProxmoxLabLockRelease/);
  assert.match(module, /ReleaseLock \$lockFile \$owner/);

  // Order matters: a surviving controller could restart the VM after the stop,
  // and stopping after the release could hit another run's VM.
  const kill = release.indexOf('Select-OpenPathProxmoxLabRunProcess');
  const stop = release.indexOf('Stop-OpenPathProxmoxLabOwnedVm');
  const unlock = release.indexOf('Invoke-OpenPathProxmoxLabLockRelease');
  assert.ok(kill !== -1 && kill < stop && stop < unlock);
});

test('desktop-survival reclaims locks only from finished runs', () => {
  const workflow = read('.github/workflows/release-scripts.yml');
  assert.match(workflow, /Reclaim lab lock from finished runs/);
  assert.match(workflow, /-ReclaimFinishedOwners/);
  const module = read('tests/e2e/ci/controllers/ProxmoxWindowsLab.psm1');
  assert.match(module, /function Invoke-OpenPathProxmoxLabStaleLockReclaim/);
  const release = read('tests/e2e/ci/controllers/proxmox-disposable-windows-release-lock.ps1');
  assert.match(release, /Invoke-OpenPathProxmoxLabStaleLockReclaim/);
  assert.match(release, /actions\/runs\//);
});

test('web-generated installer payload selects the managed-browser compatibility profile', () => {
  const service = read('api/src/services/windows-offline-installer-artifact.service.ts');
  assert.match(service, /appControlProfile:\s*['"]ManagedBrowserCompatibility['"]/);
  assert.doesNotMatch(service, /appControlProfile:\s*['"]StrictApplicationAllowlist['"]/);
  assert.doesNotMatch(service, /approvedApplicationCatalog:/);
  const offline = read('windows/lib/install/Installer.Offline.ps1');
  assert.match(offline, /AppControlProfile/);
  assert.match(offline, /ManagedBrowserCompatibility/);
  assert.match(offline, /ApprovedApplicationCatalog/);
});

test('Desktop Survival installs the reusable v2 installer with a synthetic PIN that defers enrollment', () => {
  const guest = read('tests/e2e/ci/desktop-survival/Invoke-OpenPathDesktopSurvivalGuest.ps1');
  // Without /Pin a v2 installer aborts silently with ErrorLevel 11. The lab has no reachable
  // API, so a well-formed PIN fails the exchange as offline (30) and installs with the PIN
  // deferred; v1 installers ignore /Pin.
  const pin = guest.match(/\$script:SyntheticEnrollmentPin = '([^']+)'/u)?.[1];
  assert.ok(pin, 'the guest must declare its synthetic enrollment PIN');
  assert.match(pin, /^[23456789ABCDEFGHJKMNPQRSTVWXYZ]{4}-[23456789ABCDEFGHJKMNPQRSTVWXYZ]{4}$/u);
  assert.match(
    guest,
    /Start-Process -FilePath \$PersonalizedExePath -ArgumentList @\('\/S', "\/Pin=\$script:SyntheticEnrollmentPin"\) -Wait -PassThru/u
  );
  assert.doesNotMatch(guest, /-ArgumentList '\/S' -Wait/u);
});
