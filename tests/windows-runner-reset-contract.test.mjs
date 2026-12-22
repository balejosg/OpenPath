import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, test } from 'node:test';

const currentFilePath = fileURLToPath(import.meta.url);
const repoRoot = resolve(dirname(currentFilePath), '..');

describe('Windows self-hosted runner reset contract', () => {
  test('kills stale OpenPath PowerShell update workers before removing state', () => {
    const resetScript = readFileSync(
      resolve(repoRoot, 'tests/e2e/ci/reset-self-hosted-windows-runner.ps1'),
      'utf8'
    );

    assert.match(resetScript, /C:\\OpenPath\\scripts\\Update-OpenPath\.ps1/);
    assert.match(resetScript, /C:\\OpenPath\\scripts\\Start-SSEListener\.ps1/);
    assert.ok(
      resetScript.indexOf('Get-CimInstance Win32_Process') < resetScript.indexOf("'C:\\OpenPath'")
    );
  });

  test('removes openpathd before stopping processes or emptying the install root', () => {
    const resetScript = readFileSync(
      resolve(repoRoot, 'tests/e2e/ci/reset-self-hosted-windows-runner.ps1'),
      'utf8'
    );
    const at = (text) => {
      const index = resetScript.indexOf(text);
      assert.notEqual(index, -1, `reset script should contain: ${text}`);
      return index;
    };

    at("Join-Path $PSScriptRoot 'windows-dns-engine.ps1'");
    // The service manager restarts a killed openpathd and its binary is in the root.
    assert.ok(at('Remove-OpenPathE2EDnsEngineService') < at('Get-Process -ErrorAction'));
    assert.ok(
      at('Remove-OpenPathE2EDnsEngineService') < at('Remove-Item -LiteralPath $path -Recurse')
    );
    // Adapters on the loopback resolver are moved after the normal DNS restore.
    assert.ok(at('Set-DnsClientServerAddress') < at('Reset-OpenPathE2ELoopbackResolver'));
    // What could not be cleaned fails the job instead of passing to the next one.
    assert.match(resetScript, /throw \(\$resetFailures -join/);
    // Stop-Service without -NoWait waits without limit on a shared runner.
    assert.doesNotMatch(resetScript, /^\s*(Restart|Stop|Start)-Service\b/m);
  });
});
