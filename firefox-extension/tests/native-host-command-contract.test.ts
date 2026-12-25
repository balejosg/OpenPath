import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

function rustSource(relativePath: string): string {
  return readFileSync(new URL(`../../${relativePath}`, import.meta.url), 'utf8');
}

void test('unified native host dispatches every documented action without a Python runtime', () => {
  const host = rustSource('rust/crates/openpath-native-host/src/host.rs');
  const runtimeDependency = rustSource('rust/crates/openpath-core/src/runtime_dependency.rs');
  for (const action of [
    'ping',
    'get-hostname',
    'get-machine-token',
    'get-config',
    'get-blocked-paths',
    'get-allowed-paths',
    'get-blocked-subdomains',
    'check',
    'get-policy-version',
    'get-local-content-policy',
    'get-navigation-policy',
    'get-local-hosts',
    'update-whitelist',
    'report-extension-diagnostics',
    'record-browser-activity',
    'recover-captive-portal-navigation',
  ]) {
    assert.ok(
      host.includes(`"${action}"`),
      `host.rs must dispatch the documented action ${action}`
    );
  }
  for (const action of [
    'allow-local-runtime-dependency',
    'allow-local-runtime-dependency-batch',
    'check-local-runtime-dependency',
  ]) {
    assert.ok(
      runtimeDependency.includes(`"${action}"`),
      `runtime_dependency.rs must define the documented action ${action}`
    );
  }
  assert.ok(host.includes('ACTION_ALLOW_LOCAL'));
  assert.ok(host.includes('ACTION_ALLOW_LOCAL_BATCH'));
  assert.ok(host.includes('ACTION_CHECK_LOCAL'));
  const installScript = readFileSync(
    new URL('../native/install-native-host.sh', import.meta.url),
    'utf8'
  );
  assert.ok(installScript.includes('openpath-native-host'));
  assert.ok(!installScript.includes('openpath-native-host.py'));
});

void test('native host reports an explicit policy verdict independently from DNS', () => {
  const policy = rustSource('rust/crates/openpath-core/src/policy.rs');

  assert.match(policy, /DecisionKind::Unknown/);
  assert.match(policy, /"unknown"/);
  assert.match(policy, /"blocked", "default-deny"|"default-deny"/);
  assert.match(policy, /"whitelist-domain"/);
  assert.match(policy, /"policy-inactive"/);
});

void test('native host exposes get-policy-version from the same policy snapshot', () => {
  const host = rustSource('rust/crates/openpath-native-host/src/host.rs');
  const policy = rustSource('rust/crates/openpath-core/src/policy.rs');

  assert.match(host, /fn load_policy/);
  assert.match(host, /windows_policy_version/);
  assert.match(host, /linux_policy_version/);
  assert.match(host, /"get-policy-version"/);
  assert.match(host, /"get-local-content-policy"/);
  assert.match(policy, /Sha256/);
});
