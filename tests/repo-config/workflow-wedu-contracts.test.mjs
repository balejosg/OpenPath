// Structured YAML contract tests for WEDU captive portal lab workflows and
// source-text contracts for WEDU controller scripts and documentation.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import {
  assertAnyStepRunIncludes,
  assertNoTriggers,
  assertStepOrder,
  getJob,
  getJobEntries,
  getJobNeeds,
  getRunsOn,
  getSteps,
  getUsedActions,
  hasEnvKey,
  hasTrigger,
  readWorkflow,
  requireStep,
} from './helpers/workflow-yaml.mjs';
import { assertUploadsBothRustExecutables, projectRoot, readText } from './support.mjs';

const FORBIDDEN_DOWNSTREAM_LOWER = ['class', 'room', 'path'].join('');
const FORBIDDEN_DOWNSTREAM_PASCAL = ['Class', 'room', 'Path'].join('');

test('WEDU captive portal lab workflow is manual or nightly and restores the shared runner', () => {
  const workflow = readWorkflow('.github/workflows/wedu-captive-portal-lab.yml');
  const script = readText('scripts/run-wedu-captive-portal-lab-ci.sh');
  const controller = readText('scripts/lib/wedu-captive-portal-lab-controller.sh');

  assert.ok(hasTrigger(workflow, 'workflow_dispatch'), 'WEDU lab should allow manual dispatch');
  assert.ok(hasTrigger(workflow, 'schedule'), 'WEDU lab should run on a nightly schedule');
  assertNoTriggers(
    workflow,
    ['pull_request', 'push'],
    'WEDU lab must not run on pull requests or pushes'
  );

  const job = getJob(workflow, 'wedu-lab', 'wedu-captive-portal-lab.yml');
  assert.ok(job, 'WEDU lab workflow should define a job');

  // The lab VM has no MSVC toolchain: a hosted job compiles the Rust native host and the
  // controller stages it into the checkout archive it ships to the Windows VM.
  const nativeHostJob = getJob(
    workflow,
    'build-rust-windows-native-host',
    'wedu-captive-portal-lab.yml'
  );
  assert.deepEqual(getRunsOn(nativeHostJob), ['windows-2025']);
  assert.ok(
    getSteps(nativeHostJob).some(
      (step) =>
        step?.uses === 'actions/upload-artifact@v7' &&
        step.with?.name === 'rust-windows-native-host-exe'
    ),
    'the hosted job should upload the Rust native host executable'
  );
  assertUploadsBothRustExecutables(
    getSteps(nativeHostJob).find((step) => step?.uses === 'actions/upload-artifact@v7')
  );
  assert.ok(getJobNeeds(job).includes('build-rust-windows-native-host'));
  assertStepOrder(
    job,
    (step) =>
      step?.uses === './.github/actions/build-rust-windows' &&
      step.with?.['executable-artifact'] === 'rust-windows-native-host-exe',
    (step) => step?.name === 'Run WEDU captive portal lab',
    'WEDU lab should stage the hosted Rust native host before running the lab'
  );
  assert.deepEqual(
    getRunsOn(job),
    ['self-hosted', 'Linux', 'X64', 'proxmox', 'openpath'],
    'WEDU lab should run from the Linux Proxmox controller, not the Windows runner it mutates'
  );
  assertAnyStepRunIncludes(
    job,
    'openpath-linux-102',
    'WEDU lab should verify the expected Linux controller runner'
  );
  assert.equal(
    workflow.env?.OPENPATH_WEDU_CI_PROXMOX_HOST ?? job.env?.OPENPATH_WEDU_CI_PROXMOX_HOST,
    "${{ secrets.OPENPATH_WEDU_CI_PROXMOX_HOST || vars.OPENPATH_WEDU_CI_PROXMOX_HOST || 'whitelist-proxmox' }}",
    'WEDU lab should prefer a masked controller Proxmox SSH target configured outside the public repo'
  );
  assert.ok(
    hasEnvKey(workflow, 'OPENPATH_WEDU_CI_SSH_PRIVATE_KEY') &&
      (hasEnvKey(workflow, 'OPENPATH_WEDU_CI_SSH_KEY_PATH') ||
        job.steps.some(
          (step) =>
            typeof step?.run === 'string' && step.run.includes('OPENPATH_WEDU_CI_SSH_KEY_PATH')
        )),
    'WEDU lab should configure masked Proxmox SSH identity env vars before running controller mutations'
  );
  assertAnyStepRunIncludes(
    job,
    'chmod 600 "$key_path"',
    'WEDU lab should install a masked Proxmox SSH identity before running controller mutations'
  );

  const checkoutStep = requireStep(
    job,
    (step) => step?.uses === 'actions/checkout@v6',
    'WEDU lab should use actions/checkout@v6'
  );
  assert.equal(
    checkoutStep.with?.['persist-credentials'],
    false,
    'WEDU lab should use checkout without persisted credentials'
  );

  assertStepOrder(
    job,
    (step) => step?.uses === 'actions/checkout@v6',
    (step) => step?.uses === './.github/actions/setup-node',
    'WEDU lab should checkout before setting up Node'
  );
  assertStepOrder(
    job,
    (step) => step?.uses === './.github/actions/setup-node',
    (step) =>
      typeof step?.run === 'string' &&
      step.run.includes('scripts/run-wedu-captive-portal-lab-ci.sh'),
    'WEDU lab should install Node dependencies before running the repo script'
  );
  assert.ok(
    getUsedActions(workflow).includes('actions/upload-artifact@v7'),
    'WEDU lab should upload diagnostics even when the run fails'
  );
  assertAnyStepRunIncludes(
    job,
    'scripts/run-wedu-captive-portal-lab-ci.sh',
    'WEDU lab workflow should delegate reversible VM operations to the repo script'
  );
  assert.equal(
    workflow.concurrency?.['cancel-in-progress'],
    false,
    'WEDU lab workflow should not cancel an in-flight VM restore'
  );

  assert.ok(
    script.includes('OPENPATH_WEDU_CI_WINDOWS_VMID:-110') &&
      script.includes('OPENPATH_WEDU_CI_WINDOWS_RUNNER_NAME:-}') &&
      script.includes('[ -z "$WINDOWS_RUNNER_NAME" ]'),
    'WEDU lab should default to dedicated VM 110 and skip runner checks when no runner is configured'
  );

  for (const required of [
    'trap cleanup EXIT',
    'LOCK_ACQUIRED=1',
    'openpath_wedu_acquire_remote_lock',
    'openpath_wedu_release_remote_lock',
    'stop_all_action_runner_services',
    'start_all_action_runner_services',
    'qm snapshot',
    'qm rollback',
    'bridge=vmbr10',
    'OPENPATH_WEDU_LAB_GATEWAY_TOKEN',
    'captive-portal-wedu-lab',
    'reset_gateway_captive',
    'wait_for_openpath_runner_online',
    '--proxmox-host',
    '--ssh-key-path',
  ]) {
    assert.ok(script.includes(required), `WEDU lab script should include ${required}`);
  }
  assert.ok(
    script.includes('github_api_get "repos/${repository}/actions/runners"') &&
      script.includes('get_openpath_runner_state_from_repository_runners') &&
      script.includes('get_openpath_runner_busy_from_current_repo_jobs') &&
      script.includes('get_windows_runner_service_state') &&
      script.includes('if [ "$state" = "online/busy=true" ]; then') &&
      script.includes("printf 'online/busy=false\\n'") &&
      script.includes('actions/runs?status=in_progress&per_page=100') &&
      script.includes('actions/runs/${run_id}/jobs?per_page=100') &&
      !script.includes('gh api') &&
      !script.includes('for cmd in ssh git python3 npm node iconv base64 gh ip curl; do'),
    'WEDU lab script should query runner state without requiring the GitHub CLI or repository-runner API access on the controller'
  );
  assert.ok(
    script.includes('LOCK_ACQUIRED=0') &&
      script.includes('if [ "$LOCK_ACQUIRED" -eq 1 ]; then') &&
      script.includes('reset_gateway_captive || CLEANUP_FAILED=1') &&
      script.includes(
        'openpath_wedu_release_remote_lock "$PROXMOX_HOST" "$REMOTE_LOCK_DIR" "$LOCK_OWNER"'
      ),
    'WEDU lab cleanup should only mutate the remote lab after the remote lock was acquired'
  );

  for (const required of [
    'OPENPATH_WEDU_CI_LOCK_TTL_SECONDS',
    'OPENPATH_WEDU_CI_FORCE_STALE_LOCK',
    'wedu-lock-metadata.json',
    'host',
    'pid',
    'write_lock_metadata',
    'stale WEDU lab lock',
    'OPENPATH_WEDU_OVERLAY_START_ATTEMPTS',
    'openpath_wedu_start_overlay_server',
    'LOCK_MODE="full-lab"',
  ]) {
    assert.ok(
      controller.includes(required) || script.includes(required),
      `WEDU lock/overlay contract should include ${required}`
    );
  }

  assert.ok(
    !script.includes('archive_url="$(start_overlay_server "$archive" "$guest_ip")"'),
    'WEDU lab should not start the overlay server inside command substitution because Bash waits for background jobs'
  );
  assert.ok(
    script.includes(
      'openpath_wedu_start_overlay_server "$ARTIFACT_DIR" "$HTTP_SERVER_LOG" "$archive" "$guest_ip"'
    ),
    'WEDU lab should keep the overlay server PID in the parent shell before downloading the archive from Windows'
  );
  assert.ok(
    !script.includes('ssh "$PROXMOX_HOST" "$@"'),
    'WEDU lab should shell-quote ssh command arguments before they cross the remote shell boundary'
  );
  assert.ok(
    controller.includes('function openpath_wedu_ssh_proxmox') &&
      controller.includes('StrictHostKeyChecking=accept-new') &&
      controller.includes('OPENPATH_WEDU_CI_SSH_KEY_PATH') &&
      controller.includes('IdentitiesOnly=yes') &&
      controller.includes('printf -v quoted_arg %q "$arg"') &&
      controller.includes('ssh "${ssh_options[@]}" "$host" "${quoted_args[*]}"') &&
      script.includes('openpath_wedu_ssh_proxmox "$PROXMOX_HOST" "$@"'),
    'WEDU lab should preserve arguments with spaces and safely bootstrap first-use SSH host keys'
  );
  assert.ok(
    controller.includes("subprocess.check_output(['git', '-C', root, 'ls-files', '-z'])") &&
      controller.includes('zipfile.ZipFile(archive,') &&
      script.includes('openpath_wedu_create_tracked_checkout_archive "$REPO_ROOT" "$archive"') &&
      !script.includes('git -C "$REPO_ROOT" archive --format=zip --output "$archive" HEAD'),
    'WEDU lab should package tracked working-tree files so local harness fixes are exercised before commit'
  );
  assert.ok(
    script.includes('source "$REPO_ROOT/scripts/lib/wedu-captive-portal-lab-controller.sh"') &&
      controller.includes('function openpath_wedu_stop_overlay_server') &&
      script.includes('openpath_wedu_stop_overlay_server "$HTTP_SERVER_PID"'),
    'WEDU lab controller helpers should live behind a shell module seam'
  );

  for (const [, wfJob] of getJobEntries(workflow)) {
    const labels = getRunsOn(wfJob);
    assert.ok(
      !(labels.includes('self-hosted') && labels.includes('Windows')),
      'OpenPath WEDU lab must avoid running on self-hosted Windows runners'
    );
  }
  assert.ok(
    !script.includes(FORBIDDEN_DOWNSTREAM_LOWER) && !script.includes(FORBIDDEN_DOWNSTREAM_PASCAL),
    'OpenPath WEDU lab must avoid downstream runner coupling'
  );
});

test('WEDU cheap captive portal lanes are manual-only and cannot satisfy the full lab check', () => {
  const healthcheckWorkflow = readWorkflow('.github/workflows/wedu-gateway-healthcheck.yml');
  const smokeWorkflow = readWorkflow('.github/workflows/wedu-linux-client-smoke.yml');
  const fullWorkflow = readWorkflow('.github/workflows/wedu-captive-portal-lab.yml');
  const healthcheckScript = readText('scripts/wedu-captive-portal-gateway-healthcheck.sh');
  const smokeScript = readText('scripts/run-wedu-captive-portal-gateway-client-smoke.sh');
  const docs = readText('docs/testing/wedu-captive-portal-lab.md');

  const fullJobNames = getJobEntries(fullWorkflow).map(([, job]) => job?.name);
  assert.ok(
    fullJobNames.includes('WEDU captive portal lab') ||
      fullWorkflow.name === 'WEDU captive portal lab',
    'full destructive lab check-run name must stay exact'
  );

  for (const [name, workflow] of [
    ['healthcheck', healthcheckWorkflow],
    ['linux-client-smoke', smokeWorkflow],
  ]) {
    assert.ok(hasTrigger(workflow, 'workflow_dispatch'), `${name} should allow manual dispatch`);
    assertNoTriggers(
      workflow,
      ['pull_request', 'push'],
      `${name} must not run on pull requests or pushes`
    );
    const jobNames = getJobEntries(workflow).map(([, job]) => job?.name);
    assert.ok(
      workflow.name !== 'WEDU captive portal lab' && !jobNames.includes('WEDU captive portal lab'),
      `${name} must not reuse the full lab check-run name`
    );
  }

  assert.ok(
    !hasTrigger(smokeWorkflow, 'schedule'),
    'linux-client-smoke should be manual-only (no schedule)'
  );
  assert.ok(
    hasTrigger(healthcheckWorkflow, 'schedule') &&
      healthcheckWorkflow.on.schedule.some((entry) => entry?.cron === '7 * * * *'),
    'healthcheck should run hourly via cron to catch gateway IP flushes early'
  );

  const healthcheckNames = [
    healthcheckWorkflow.name,
    ...getJobEntries(healthcheckWorkflow).map(([, job]) => job?.name),
  ];
  const smokeNames = [
    smokeWorkflow.name,
    ...getJobEntries(smokeWorkflow).map(([, job]) => job?.name),
  ];
  assert.ok(
    healthcheckNames.includes('WEDU gateway healthcheck') &&
      smokeNames.includes('WEDU Linux client smoke'),
    'cheap lanes should use distinct check-run names'
  );
  assert.ok(
    healthcheckScript.includes('"healthcheck"') && smokeScript.includes('"linux-client-smoke"'),
    'cheap lanes should acquire the shared remote WEDU lock with lane-specific modes'
  );
  assert.ok(
    healthcheckScript.includes('systemctl is-active --quiet wedu-captive-portal') &&
      healthcheckScript.includes('systemctl is-active --quiet dnsmasq') &&
      healthcheckScript.includes('systemctl is-active --quiet wedu-lab-firewall') &&
      healthcheckScript.includes('systemctl is-active --quiet wedu-lab-network'),
    'gateway healthcheck should verify the gateway services through QGA'
  );
  assert.ok(
    healthcheckScript.includes('ip -4 addr show') &&
      healthcheckScript.includes("grep -q '10\\\\.77\\\\.0\\\\.1/24'"),
    'gateway healthcheck should verify the gateway lab address through QGA'
  );
  assert.ok(
    healthcheckScript.includes("gateway_exec 'curl -fsS http://10.77.0.1/'") &&
      !healthcheckScript.includes('portal_body="$(curl -fsS "$GATEWAY_URL/"'),
    'gateway healthcheck should probe the portal body from inside VM 121 through QGA'
  );
  assert.ok(
    healthcheckScript.includes('CLEANUP_FAILED=0') &&
      healthcheckScript.includes(
        'set_gateway_mode /lab/authenticated >/dev/null || CLEANUP_FAILED=1'
      ) &&
      healthcheckScript.includes('if [ "$CLEANUP_FAILED" -ne 0 ]; then'),
    'gateway healthcheck should fail the job when cleanup cannot restore a previously authenticated gateway'
  );
  assert.ok(
    smokeScript.includes('Windows runner VM $WINDOWS_VMID is already attached to vmbr10') &&
      smokeScript.includes('vmbr10') &&
      smokeScript.includes('OPENPATH_WEDU_CI_LINUX_CLIENT_VMID'),
    'Linux client smoke should guard the real Windows runner before moving VM 104'
  );
  assert.ok(
    docs.includes('optional preflight only') && docs.includes('do not satisfy the promotion gate'),
    'docs should state cheap lanes are not release evidence'
  );
});

test('the WEDU checkout archive carries the staged (gitignored) Rust prebuilts', () => {
  const root = mkdtempSync(join(tmpdir(), 'openpath-wedu-archive-'));
  const archive = join(root, '..', `${root.split('/').pop()}.zip`);
  const staged = [
    'windows/agent/prebuilt/openpathd.exe',
    'windows/agent/prebuilt/openpathd.prebuilt.json',
    'windows/native-host/prebuilt/OpenPath-NativeHost.exe',
    'windows/native-host/prebuilt/OpenPath-NativeHost.prebuilt.json',
  ];
  // A git hook exports GIT_DIR/GIT_INDEX_FILE; inherited, they would point at the real repository.
  const env = Object.fromEntries(
    Object.entries(process.env).filter(([name]) => !name.startsWith('GIT_'))
  );
  try {
    for (const name of ['tracked.txt', ...staged, 'untracked.txt']) {
      mkdirSync(dirname(join(root, name)), { recursive: true });
      writeFileSync(join(root, name), name);
    }
    execFileSync('git', ['init', '--quiet'], { cwd: root, env });
    execFileSync('git', ['add', 'tracked.txt'], { cwd: root, env });
    execFileSync(
      'bash',
      [
        '-c',
        'source "$1" && openpath_wedu_create_tracked_checkout_archive "$2" "$3"',
        'bash',
        join(projectRoot, 'scripts/lib/wedu-captive-portal-lab-controller.sh'),
        root,
        archive,
      ],
      { env }
    );
    const names = execFileSync(
      'python3',
      [
        '-c',
        'import sys, zipfile; print("\\n".join(zipfile.ZipFile(sys.argv[1]).namelist()))',
        archive,
      ],
      { encoding: 'utf8' }
    );
    assert.deepEqual(names.trim().split('\n').sort(), ['tracked.txt', ...staged].sort());
  } finally {
    rmSync(root, { recursive: true, force: true });
    rmSync(archive, { force: true });
  }
});
