import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { HealthReportSubmitInput } from '../src/schemas/index.js';

const currentDir = dirname(fileURLToPath(import.meta.url));
const repoRoot = resolve(currentDir, '../..');
const skipOnWindows = process.platform === 'win32';

function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

function sendLinuxHealthReport(args: string[]): Record<string, unknown> {
  const workDir = mkdtempSync(join(tmpdir(), 'openpath-health-payload-'));
  try {
    const etcDir = join(workDir, 'etc');
    const stateDir = join(workDir, 'state');
    const binDir = join(workDir, 'bin');
    const captureFile = join(workDir, 'payload.json');
    mkdirSync(etcDir, { recursive: true });
    mkdirSync(stateDir, { recursive: true });
    mkdirSync(binDir, { recursive: true });

    writeFileSync(join(etcDir, 'health-api-url.conf'), 'https://control.example.test\n');
    writeFileSync(
      join(etcDir, 'whitelist-url.conf'),
      'https://control.example.test/w/token123/whitelist.txt\n'
    );

    const curlPath = join(binDir, 'curl');
    writeFileSync(
      curlPath,
      `#!/bin/bash
prev=""
for arg in "$@"; do
  if [ "$prev" = "-d" ]; then
    printf '%s' "$arg" > "$CAPTURE_FILE"
  fi
  prev="$arg"
done
printf '200'
exit 0
`
    );
    chmodSync(curlPath, 0o755);

    const quotedArgs = args.map(shellQuote).join(' ');
    const script = `
export PATH=${shellQuote(`${binDir}:${process.env.PATH ?? ''}`)}
export CAPTURE_FILE=${shellQuote(captureFile)}
export ETC_CONFIG_DIR=${shellQuote(etcDir)}
export VAR_STATE_DIR=${shellQuote(stateDir)}
export INSTALL_DIR=${shellQuote(join(workDir, 'install'))}
export LOG_FILE=${shellQuote(join(workDir, 'openpath.log'))}
source ${shellQuote(join(repoRoot, 'linux/lib/common.sh'))}
send_health_report_to_api ${quotedArgs}
`;
    const result = spawnSync('bash', ['-c', script], { encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    if (!existsSync(captureFile)) {
      assert.fail(`health report body was not captured: ${result.stderr}`);
    }
    return JSON.parse(readFileSync(captureFile, 'utf8')) as Record<string, unknown>;
  } finally {
    rmSync(workDir, { recursive: true, force: true });
  }
}

describe('Linux health report payload (real function)', () => {
  it(
    'sends a healthy report that passes HealthReportSubmitInput without an envelope',
    { skip: skipOnWindows },
    () => {
      const body = sendLinuxHealthReport([
        'HEALTHY',
        '',
        'true',
        'true',
        '0',
        '1.2.3',
        'active',
        '5',
      ]);

      assert.doesNotThrow(() => HealthReportSubmitInput.parse(body));
      assert.equal(typeof body.hostname, 'string');
      assert.ok((body.hostname as string).length > 0);
      assert.equal(body.status, 'HEALTHY');
      assert.equal(body.platform, 'linux');
      assert.equal(body.firewallState, true);
      assert.equal(body.whitelistAgeHours, 5);
      assert.equal(Object.hasOwn(body, 'json'), false);
      assert.equal(Object.hasOwn(body, 'reasonCodes'), false);
    }
  );

  it('validates a fail-open report with reasonCodes', { skip: skipOnWindows }, () => {
    const body = sendLinuxHealthReport([
      'FAIL_OPEN',
      'fail_open_activated',
      'true',
      'true',
      '0',
      '1.2.3',
      'inactive',
      '1',
      '',
      '',
      '',
      'fail_open_activated',
    ]);

    const parsed = HealthReportSubmitInput.parse(body);
    assert.equal(parsed.status, 'FAIL_OPEN');
    assert.deepEqual(parsed.reasonCodes, ['fail_open_activated']);
  });

  it('omits a negative whitelistAgeHours value', { skip: skipOnWindows }, () => {
    const body = sendLinuxHealthReport([
      'HEALTHY',
      '',
      'true',
      'true',
      '0',
      '1.2.3',
      'active',
      '-4',
    ]);

    assert.doesNotThrow(() => HealthReportSubmitInput.parse(body));
    assert.equal(Object.hasOwn(body, 'whitelistAgeHours'), false);
  });

  it(
    'filters invalid and duplicate reason codes and caps them at 32',
    { skip: skipOnWindows },
    () => {
      const body = sendLinuxHealthReport([
        'DEGRADED',
        'dnsmasq_restart',
        'true',
        'false',
        '1',
        '1.2.3',
        'active',
        '2',
        '',
        '',
        '',
        'BadCode fail_open_activated fail_open_activated path/to abc abc ab',
      ]);

      const parsed = HealthReportSubmitInput.parse(body);
      assert.deepEqual(parsed.reasonCodes, ['fail_open_activated', 'abc']);

      const manyCodes = Array.from({ length: 35 }, (_, index) => `reason_code_${index}`).join(' ');
      const capped = sendLinuxHealthReport([
        'DEGRADED',
        'dnsmasq_restart',
        'true',
        'false',
        '1',
        '1.2.3',
        'active',
        '2',
        '',
        '',
        '',
        manyCodes,
      ]);
      const parsedCapped = HealthReportSubmitInput.parse(capped);
      assert.equal(parsedCapped.reasonCodes?.length, 32);
      assert.equal(parsedCapped.reasonCodes?.[0], 'reason_code_0');
      assert.equal(parsedCapped.reasonCodes?.[31], 'reason_code_31');
    }
  );
});
