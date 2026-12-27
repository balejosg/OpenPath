import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  assertNoYamlValueMatches,
  assertStepOrder,
  collectYamlScalars,
  findStep,
  getAllSteps,
  getJob,
  getJobNeeds,
  getRunsOn,
  getUsedActions,
  readWorkflow,
  readYamlFile,
  requireStep,
  readAction,
} from './helpers/workflow-yaml.mjs';
import { readText } from './support.mjs';

function serviceEnv(service, key) {
  const environment = service?.environment;
  if (Array.isArray(environment)) {
    const prefix = `${key}=`;
    const entry = environment.find(
      (value) => typeof value === 'string' && value.startsWith(prefix)
    );
    return entry === undefined ? undefined : entry.slice(prefix.length);
  }
  if (environment && typeof environment === 'object') {
    return environment[key];
  }
  return undefined;
}

function extractFunctionBody(text, functionName) {
  const pattern = new RegExp(`function ${functionName}\\s*\\{[\\s\\S]*?\\n\\}`, 'm');
  const match = text.match(pattern);
  assert.ok(match, `Expected function ${functionName} to exist`);
  return match[0];
}

test('installer exposes a strict -OfflineConfigPath entrypoint wired to the offline module', () => {
  const installer = readText('windows/Install-OpenPath.ps1');

  assert.match(
    installer,
    /\[string\]\$OfflineConfigPath = ""/,
    'Install-OpenPath.ps1 must accept -OfflineConfigPath for self-contained installs'
  );
  assert.match(
    installer,
    /Installer\.Offline\.ps1/,
    'Install-OpenPath.ps1 must dot-source the offline helper module'
  );
  assert.match(
    installer,
    /Read-OpenPathOfflineConfig/,
    'Install-OpenPath.ps1 must validate the offline configuration before mutating the system'
  );
});

test('offline acrylic install never downloads or falls back to Chocolatey', () => {
  const offlineModule = readText('windows/lib/install/Installer.Offline.ps1');

  const localAcrylic = extractFunctionBody(offlineModule, 'Install-AcrylicDNSFromLocalSource');
  assert.doesNotMatch(
    localAcrylic,
    /https?:\/\//i,
    'offline Acrylic install must never download from a URL'
  );
  assert.doesNotMatch(
    localAcrylic,
    /choco/i,
    'offline Acrylic install must never fall back to Chocolatey'
  );
});

test('offline payload manifest validation fails closed on missing or mismatched payloads', () => {
  const offlineModule = readText('windows/lib/install/Installer.Offline.ps1');
  const manifestCheck = extractFunctionBody(offlineModule, 'Assert-OpenPathOfflinePayloadManifest');

  assert.match(
    offlineModule,
    /function Get-OpenPathOfflinePayloadSha256\b/,
    'manifest validation must expose a dedicated payload hash provider'
  );
  assert.match(
    manifestCheck,
    /Get-OpenPathOfflinePayloadSha256/,
    'manifest validation must hash staged payloads through the provider'
  );
  assert.match(
    offlineModule,
    /\[System\.IO\.File\]::OpenRead\(\$Path\)/,
    'payload hash provider must use a literal .NET file stream'
  );
  assert.match(
    offlineModule,
    /Assert-OpenPathOfflinePayloadManifest/,
    'manifest validation entrypoint should exist for the installer pipeline'
  );
});

test('pending enrollment state uses machine-scope DPAPI so SYSTEM can retry it', () => {
  const offlineModule = readText('windows/lib/install/Installer.Offline.ps1');

  const savePending = extractFunctionBody(offlineModule, 'Save-OpenPathPendingEnrollmentState');
  assert.match(
    savePending,
    /DataProtectionScope::?LocalMachine|\[System\.Security\.Cryptography\.DataProtectionScope\]::LocalMachine/,
    'pending enrollment token must use machine-scope DPAPI so SYSTEM can retry it'
  );
});

test('startup update cycle consumes pending enrollment without exposing the bearer token', () => {
  const updateRuntime = readText('windows/lib/Update.Runtime.psm1');

  assert.match(
    updateRuntime,
    /Invoke-OpenPathPendingEnrollmentRetry/,
    'update cycle must attempt pending-enrollment retry on startup/watchdog runs'
  );
  assert.match(
    updateRuntime,
    /Installer\.Offline\.ps1/,
    'update cycle should dot-source the installed offline helper module'
  );
});

test('offline staging makes browser artifacts mandatory instead of warning-only', () => {
  const staging = readText('windows/lib/install/Installer.Staging.ps1');

  assert.match(
    staging,
    /RequireCompleteStaging/,
    'staging runtime copy must support a mandatory-artifact mode for offline installs'
  );
});

test('uninstall removes pending enrollment state with the data directory', () => {
  const uninstall = readText('windows/Uninstall-OpenPath.ps1');

  assert.match(
    uninstall,
    /pending-enrollment/,
    'uninstall must explicitly remove pending enrollment state files'
  );
});

test('offline installer Pester suite exists and is registered in the aggregate run', () => {
  const aggregateSuite = readText('windows/tests/Windows.Tests.ps1');
  assert.match(
    aggregateSuite,
    /"Windows\.OfflineInstaller\.Tests\.ps1"/,
    'aggregate Windows suite should include the offline installer Pester coverage'
  );

  const pesterSuite = readText('windows/tests/Windows.OfflineInstaller.Tests.ps1');
  for (const marker of [
    'Read-OpenPathOfflineConfig',
    'Assert-OpenPathOfflinePayloadManifest',
    'Install-AcrylicDNSFromLocalSource',
    'Save-OpenPathPendingEnrollmentState',
    'Invoke-OpenPathPendingEnrollmentRetry',
    'Chocolatey',
    'EXPIRED',
  ]) {
    assert.match(
      pesterSuite,
      new RegExp(marker.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')),
      `Pester suite should cover ${marker}`
    );
  }
});

test('offline installer build helpers enforce trailer format, payload inventory, and NSIS pin', () => {
  const placeholderGenerator = readText(
    'windows/offline-installer/scripts/generate-trailer-placeholder.mjs'
  );
  for (const marker of ['OPWSI1', 'OPWS', '65536', '52', '16']) {
    assert.ok(
      placeholderGenerator.includes(marker),
      `trailer placeholder generator should encode ${marker}`
    );
  }

  const manifestBuilder = readText('windows/offline-installer/scripts/build-payload-manifest.mjs');
  for (const requiredPayload of [
    'payloads/acrylic/Acrylic-Portable.zip',
    'openpath-firefox-extension.xpi',
    'metadata.json',
    'VERSION',
  ]) {
    assert.ok(
      manifestBuilder.includes(requiredPayload),
      `payload manifest builder should require ${requiredPayload}`
    );
  }
  assert.match(
    manifestBuilder,
    /process\.exit\(1\)|throw new Error/,
    'payload manifest builder should fail closed on missing payloads'
  );

  const nsisHashes = JSON.parse(readText('windows/offline-installer/nsis-hashes.json'));
  assert.equal(nsisHashes.version, '3.10');
  assert.ok(
    Array.isArray(nsisHashes.acceptedMakensisSha256) &&
      nsisHashes.acceptedMakensisSha256.length > 0,
    'nsis-hashes.json should list accepted makensis.exe SHA-256 digests'
  );

  const verifyScript = readText('windows/offline-installer/scripts/verify-nsis.ps1');
  assert.match(verifyScript, /Get-FileHash/);
  assert.match(verifyScript, /exit 1/, 'verify-nsis.ps1 must exit non-zero on hash mismatch');
  assert.match(
    verifyScript,
    /GetEnvironmentVariable\('ProgramFiles\(x86\)'\)/,
    'verify-nsis.ps1 must inspect the standard Program Files (x86) environment location'
  );
  assert.ok(
    verifyScript.includes("Join-Path $programFilesX86 'NSIS\\makensis.exe'"),
    'verify-nsis.ps1 must inspect the standard Chocolatey NSIS installation path'
  );

  const appendScript = readText('windows/offline-installer/scripts/append-trailer-placeholder.mjs');
  assert.match(
    appendScript,
    /trailer-placeholder\.bin/,
    'append step should concatenate the committed placeholder onto the compiled exe'
  );
  assert.match(appendScript, /OpenPath-Windows-Setup-Template\.exe/);

  const nsiSource = readText('windows/offline-installer/OpenPath-Windows-Setup.nsi');
  for (const marker of ['Install-OpenPath.ps1', '-OfflineConfigPath', 'payload-manifest.json']) {
    assert.ok(nsiSource.includes(marker), `NSIS source should reference ${marker}`);
  }
  assert.match(
    nsiSource,
    /File \/r \/x [\s\S]*offline-installer\\build/,
    'NSIS must exclude its build inputs and outputs from the packaged runtime'
  );
  assert.match(
    nsiSource,
    /SetOutPath "\$INSTDIR\\runtime"[\s\S]*File \/r "\$\{REPO_ROOT\}\\runtime\\\*\.\*"/,
    'runtime assets must be extracted beneath the runtime package directory'
  );
  assert.match(
    nsiSource,
    /SetOutPath "\$INSTDIR\\firefox-release"[\s\S]*firefox-release\\\*\.\*/,
    'signed Firefox artifacts must retain their package directory'
  );
  assert.doesNotMatch(
    nsiSource,
    /chromium-managed/,
    'OpenPath ships no Chromium extension, so the installer must not package one'
  );
  assert.doesNotMatch(
    manifestBuilder,
    /chromium-managed/,
    'the payload manifest must not require Chromium extension artifacts'
  );
  assert.doesNotMatch(nsiSource, /\.pem\b/i, 'the installer must not reference private keys');
  const manifestBuilderSource = readText(
    'windows/offline-installer/scripts/build-payload-manifest.mjs'
  );
  assert.match(
    manifestBuilderSource,
    /toManifestEntry\(filePath, treeRoot, `repo:\$\{tree\}`, packagePrefix\)/,
    'payload manifest paths must match the NSIS extraction roots'
  );
  assert.match(
    manifestBuilderSource,
    /offline-installer', 'build'/,
    'payload manifest must exclude the NSIS build directory'
  );
  assert.match(
    nsiSource,
    /File \/r \/x "offline-installer\\build" \/x "tests" "\$\{REPO_ROOT\}\\windows\\\*\.\*"/,
    'NSIS must exclude test directories from the packaged Windows payload'
  );
  assert.match(
    manifestBuilderSource,
    /join\(treeRoot, 'tests'\)/,
    'payload manifest must exclude windows/tests from the packaged Windows payload'
  );
  assert.match(
    manifestBuilderSource,
    /join\(treeRoot, 'offline-installer', 'tests'\)/,
    'payload manifest must exclude windows/offline-installer/tests from the packaged Windows payload'
  );
  const staging = readText('windows/lib/install/Installer.Staging.ps1');
  assert.match(staging, /Join-Path \$ScriptDir 'firefox-release'/);
  assert.doesNotMatch(staging, /Join-Path \$ScriptDir 'chromium-managed'/);
  assert.doesNotMatch(nsiSource, /classroompath/i, 'NSIS template must stay wrapper-agnostic');
});

test('Windows offline installer canary is read-only unless installation is explicit', () => {
  const canary = readText('tests/e2e/ci/run-windows-offline-installer-canary.ps1');

  for (const marker of [
    'Read-Trailer.ps1',
    'ExpectedClassroomId',
    'Get-FileHash',
    'trailer-validation-failed',
    '[switch]$Install',
    'OfflineConfigPath',
  ]) {
    assert.ok(canary.includes(marker), `Windows canary should include ${marker}`);
  }
  assert.match(canary, /if \(\$Install\)/, 'installation must be opt-in');
  assert.match(canary, /status = 'ok'/, 'canary should emit safe success JSON');
  assert.match(canary, /status = 'failed'/, 'canary should emit safe failure JSON');
  assert.doesNotMatch(canary, /EnrollmentToken|accessToken|Bearer/i);
});

test('NSIS extracts offline manifest and payloads under the installer root', () => {
  const nsiSource = readText('windows/offline-installer/OpenPath-Windows-Setup.nsi');
  const rootOutput = nsiSource.indexOf('SetOutPath "$INSTDIR"');
  const runtimeOutput = nsiSource.indexOf('SetOutPath "$INSTDIR\\runtime"');
  const payloadOutput = nsiSource.indexOf('SetOutPath "$INSTDIR\\payloads\\acrylic"');
  const manifestFile = nsiSource.indexOf('File /oname=payload-manifest.json');
  const versionFile = nsiSource.indexOf('File /oname=VERSION');
  const acrylicFile = nsiSource.indexOf('File /oname=Acrylic-Portable.zip');

  assert.ok(rootOutput >= 0, 'NSIS must establish the installer root output path');
  assert.match(
    nsiSource,
    /SetOutPath "\$INSTDIR"[\s\S]*File "\/oname=Install-OpenPath\.ps1" "\$\{REPO_ROOT\}\\windows\\Install-OpenPath\.ps1"/,
    'NSIS must materialize the offline entrypoint explicitly at the installer root'
  );
  assert.ok(runtimeOutput > rootOutput, 'NSIS must switch to the runtime output path explicitly');
  assert.ok(
    payloadOutput > runtimeOutput,
    'NSIS must switch to the payload output path explicitly'
  );
  assert.ok(
    manifestFile > rootOutput && manifestFile < runtimeOutput,
    'payload-manifest.json must be copied to the installer root'
  );
  assert.ok(
    versionFile > rootOutput && versionFile < runtimeOutput,
    'VERSION must be copied to the installer root'
  );
  assert.ok(acrylicFile > payloadOutput, 'Acrylic must be copied below the payloads root');
  assert.deepEqual(
    Object.keys(JSON.parse(readText('windows/offline-installer/payload-pins.json'))),
    ['acrylic'],
    'Firefox must not travel inside the installer: it is downloaded from Mozilla only when missing'
  );
});

test('Windows release evidence prepares the personalized NSIS executable for the external controller lane', () => {
  const executableLane = readText('tests/e2e/ci/run-windows-offline-installer-exe.ps1');
  for (const marker of [
    'Start-Process',
    "-ArgumentList @('/S')",
    'Read-Trailer.ps1',
    'pending-enrollment.json.dpapi',
    'Assert-EqualValue',
    'Invoke-OpenPathPendingEnrollmentRetry',
    'HttpListener',
    'netsh http add urlacl',
    'netsh http delete urlacl',
    '$urlAclAdded = $false',
    'https://localhost:',
    'pendingStateCleared = $true',
  ]) {
    assert.ok(executableLane.includes(marker), `Windows executable lane should include ${marker}`);
  }
  assert.match(
    readText('tests/e2e/ci/run-windows-offline-installer-exe.ps1'),
    /Write-SafeEvidence[\s\S]*payloadManifestValidated = \$true/,
    'Windows executable evidence must report manifest validation without writing credentials'
  );
  assert.doesNotMatch(
    readText('tests/e2e/ci/run-windows-offline-installer-exe.ps1'),
    /Write-SafeEvidence[\s\S]*(?:enrollmentToken|Bearer|accessToken)/i,
    'Windows executable evidence must not contain auth material'
  );

  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const templateJob = getJob(workflow, 'windows-offline-template', 'release-scripts.yml');
  const nsiSource = readText('windows/offline-installer/OpenPath-Windows-Setup.nsi');
  const workflowScalars = collectYamlScalars(workflow).map((scalar) => scalar.value);
  for (const marker of [
    'Create personalized NSIS executable',
    'Validate personalized trailer with PowerShell',
    '-GenerateOnly',
    'Upload exact HTTP-generated candidate',
    'run-windows-desktop-survival-suite.ps1',
  ]) {
    assert.ok(
      workflowScalars.some((value) => value.includes(marker)),
      `release workflow should include ${marker}`
    );
  }
  assertNoYamlValueMatches(
    workflow,
    /Execute the personalized NSIS executable E2E|Upload personalized NSIS E2E evidence/,
    'the hosted workflow must not execute the destructive installer lane or claim its evidence'
  );
  const trailerValidationStep = requireStep(
    templateJob,
    'Validate personalized trailer with PowerShell'
  );
  const personalizedBuildStep = requireStep(templateJob, 'Create personalized NSIS executable');
  const prepareContrastStep = requireStep(templateJob, 'Prepare PolicyConverter contrast inputs');
  assert.ok(
    trailerValidationStep.run.includes('Read-Trailer.ps1'),
    'release workflow must validate the customized trailer with the canonical PowerShell reader before launching NSIS'
  );
  assertStepOrder(
    templateJob,
    'Create personalized NSIS executable',
    'Validate personalized trailer with PowerShell',
    'the personalized executable must be created before its PowerShell trailer validation'
  );
  assert.ok(
    templateJob.steps.indexOf(personalizedBuildStep) <
      templateJob.steps.indexOf(prepareContrastStep)
  );
  assert.ok(
    personalizedBuildStep.run.includes('create-personalized-test-installer.mjs'),
    'the release workflow must create the personalized executable in its own step'
  );
  assert.ok(
    trailerValidationStep.run.includes('Test-Path -LiteralPath $validationPath -PathType Leaf'),
    'PowerShell trailer validation must use the output file because a script exit code is not a native process exit code'
  );
  assert.match(
    trailerValidationStep.run,
    /powershell\.exe[\s\S]*-File \$readerPath/,
    'preflight must exercise the same Windows PowerShell executable that NSIS launches'
  );
  assert.ok(
    !/\$readerExitCode\s*=\s*\$LASTEXITCODE/u.test(trailerValidationStep.run),
    'PowerShell trailer validation must not treat the native-process exit code as the script result'
  );

  const compileNsisStep = requireStep(templateJob, 'Compile NSIS template');
  assert.equal(
    compileNsisStep.with?.['script-file'],
    'windows/offline-installer/OpenPath-Windows-Setup.nsi',
    'the NSIS action must compile the repository offline-installer script explicitly'
  );
  for (const step of getAllSteps(workflow)) {
    assert.equal(
      Object.hasOwn(step?.with ?? {}, 'nsis-version'),
      false,
      'the NSIS action must not use the unsupported nsis-version input'
    );
  }

  assert.match(
    executableLane,
    /failureStage\s*=\s*\$script:CurrentStage/,
    'Windows EXE evidence must preserve a safe failure stage for diagnosis'
  );
  assert.match(
    executableLane,
    /installerExitCode\s*=\s*\$installExitCode/,
    'Windows EXE evidence must preserve the installer exit code when available'
  );
  assert.match(
    executableLane,
    /installerStatus\s*=\s*Get-SafeInstallerStatus/,
    'Windows EXE evidence must preserve only the bounded NSIS stage status for diagnosis'
  );
  assert.match(
    executableLane,
    /ReadAllBytes[\s\S]*bytes\.Length\s*-ne\s*2[\s\S]*switch \(\$stage\)/,
    'Windows EXE evidence must decode only the fixed two-byte NSIS stage marker'
  );
  assert.match(
    executableLane,
    /Get-ChildItem[\s\S]*"\$NamePrefix-status\*\.txt"[\s\S]*Get-SafeInstallerStatus/,
    "Windows EXE failure evidence must inspect only this executable's bounded stage markers without uploading paths or logs"
  );
  const failureEvidenceBlock = executableLane.slice(
    executableLane.lastIndexOf('catch {'),
    executableLane.lastIndexOf('finally {')
  );
  assert.doesNotMatch(
    failureEvidenceBlock,
    /Exception\.Message|Receive-Job|openpath\.log/,
    'Windows EXE failure evidence must not upload raw exception or installer logs'
  );

  assert.match(
    nsiSource,
    /SetOutPath "\$INSTDIR\\scripts"[\s\S]*File "\/oname=Read-Trailer\.ps1" "\$\{REPO_ROOT\}\\windows\\offline-installer\\scripts\\Read-Trailer\.ps1"/,
    'NSIS must load its trailer reader from an explicit repository path'
  );
  assert.match(
    nsiSource,
    /File "\/oname=Exchange-EnrollmentPin\.ps1" "\$\{REPO_ROOT\}\\windows\\offline-installer\\scripts\\Exchange-EnrollmentPin\.ps1"/,
    'NSIS must stage the enrollment PIN exchange helper before validating v2 trailers'
  );
  assert.match(nsiSource, /!include "nsDialogs\.nsh"/);
  assert.match(nsiSource, /\$\{GetOptions\} \$CommandLineParameters "\/Pin="/);
  assert.match(nsiSource, /-PinExchangeResultPath "\$INSTDIR\\pin-exchange-result\.json"/);
  assert.match(nsiSource, /-DeferredEnrollmentPinPath "\$INSTDIR\\deferred-enrollment-pin\.txt"/);
  assert.match(
    nsiSource,
    /CopyFiles \/SILENT "\$EXEDIR\\\$EXEFILE" "\$INSTDIR"[\s\S]*-ExecutablePath "\$INSTDIR\\\$EXEFILE"/,
    'NSIS must pass an exact temporary copy of the running executable to the trailer reader'
  );
  assert.match(
    nsiSource,
    /OpenPathOfflineSetup-\$EXEFILE-status\.txt/,
    'NSIS must expose only a bounded stage status file for safe executable-lane diagnosis'
  );
  assert.match(
    nsiSource,
    /FileWriteByte/,
    'NSIS stage status must use an unambiguous bounded byte representation'
  );
  assert.match(
    nsiSource,
    /OpenPathOfflineSetup-\$EXEFILE-status-\$R1\.txt/,
    'NSIS must preserve one bounded stage marker per installer phase'
  );
  const readTrailerSection = nsiSource.slice(
    nsiSource.indexOf('Function ReadOfflineTrailer'),
    nsiSource.indexOf('FunctionEnd', nsiSource.indexOf('Function ReadOfflineTrailer'))
  );
  const trailerResultOffset = readTrailerSection.indexOf("' $0");
  const trailerBranchOffset = readTrailerSection.indexOf(
    'IfFileExists "$INSTDIR\\offline-config.json" trailer_output_present trailer_output_missing'
  );
  const trailerEvidenceOffset = readTrailerSection.indexOf(
    'Push "${OFFLINE_STAGE_READ_TRAILER_EXIT}"'
  );
  const trailerExecOffset = readTrailerSection.indexOf('ExecWait \'"$NativePowerShellPath"');
  const trailerOutputCleanupOffset = readTrailerSection.indexOf(
    'Delete "$INSTDIR\\offline-config.json"'
  );
  assert.ok(trailerResultOffset >= 0, 'NSIS must capture the trailer reader result');
  assert.ok(trailerExecOffset >= 0, 'NSIS must invoke the canonical trailer reader');
  assert.ok(
    trailerOutputCleanupOffset >= 0 && trailerOutputCleanupOffset < trailerExecOffset,
    'NSIS must remove stale trailer output before invoking the reader'
  );
  assert.ok(trailerBranchOffset > trailerResultOffset, 'NSIS must branch on the trailer result');
  assert.ok(
    trailerEvidenceOffset > trailerBranchOffset,
    'NSIS must branch before an evidence helper can affect the result register'
  );
  assert.match(
    readTrailerSection,
    /IfFileExists "\$INSTDIR\\offline-config\.json" trailer_output_present trailer_output_missing/,
    'NSIS must require the canonical trailer reader output before continuing'
  );
  assert.match(
    readTrailerSection,
    /trailer_output_present:[\s\S]*OFFLINE_STAGE_READ_TRAILER_OUTPUT_PRESENT[\s\S]*Goto trailer_ok/,
    'NSIS must record a successful trailer output commit before continuing'
  );
  assert.match(
    readTrailerSection,
    /trailer_output_missing:[\s\S]*OFFLINE_STAGE_READ_TRAILER_OUTPUT_MISSING[\s\S]*Goto trailer_failed/,
    'NSIS must record a missing trailer output before failing closed'
  );
  assert.match(
    readTrailerSection,
    /ExecWait '"\$NativePowerShellPath" -NoProfile[^']*' \$0/,
    'NSIS must synchronously invoke the built-in Windows PowerShell executable with an explicit quoted path'
  );
  assert.doesNotMatch(
    readTrailerSection,
    /nsExec::ExecToLog/,
    'NSIS trailer validation must not collapse nsExec error strings into a numeric marker'
  );
  const runInstallerSection = nsiSource.slice(
    nsiSource.indexOf('Section "RunInstaller"'),
    nsiSource.indexOf('SectionEnd', nsiSource.indexOf('Section "RunInstaller"'))
  );
  assert.match(
    runInstallerSection,
    /ExecWait '"\$NativePowerShellPath" -NoProfile[^']*' \$1/,
    'NSIS must synchronously invoke the offline installer through the same explicit PowerShell path'
  );
  assert.doesNotMatch(
    runInstallerSection,
    /nsExec::ExecToLog/,
    'NSIS offline installation must not depend on plugin-specific error strings'
  );
  assert.match(
    runInstallerSection,
    /StrCmp \$1 0 installer_done installer_check_pending[\s\S]*installer_check_pending:\s+StrCmp \$1 60 installer_pending installer_child_failed[\s\S]*installer_child_failed:[\s\S]*SetErrorLevel \$1[\s\S]*Abort[\s\S]*installer_exec_error:[\s\S]*SetErrorLevel 1[\s\S]*Abort/,
    'NSIS must abort visibly and preserve a non-zero exit when the PowerShell child fails or cannot launch'
  );
  const pendingBlock = runInstallerSection.slice(runInstallerSection.indexOf('installer_pending:'));
  assert.match(
    pendingBlock,
    /^installer_pending:\s+(?:;[^\n]*\n\s*)*MessageBox MB_ICONINFORMATION\|MB_OK "OpenPath is installed[^"]*" \/SD IDOK\s+SetErrorLevel 60\s+Goto installer_done/u,
    'exit 60 (installed, enrollment pending) is a success notice, not a failure, and keeps exit code 60 for silent callers'
  );
  const normalizeStatusSource = nsiSource.slice(
    nsiSource.indexOf('Function NormalizeOfflineStatusByte'),
    nsiSource.indexOf('Function WriteOfflineStage')
  );
  assert.match(
    normalizeStatusSource,
    /StrCmp \$R0 "error"[\s\S]*Push "\$\{OFFLINE_STATUS_EXEC_ERROR\}"/,
    'NSIS evidence must encode launch failures with a reserved byte value'
  );
  assert.match(
    normalizeStatusSource,
    /StrCmp \$R0 "timeout"[\s\S]*Push "\$\{OFFLINE_STATUS_EXEC_TIMEOUT\}"/,
    'NSIS evidence must encode timeout failures with a reserved byte value'
  );
  assert.match(
    normalizeStatusSource,
    /StrCmp \$R0 "" offline_status_exec_error/,
    'NSIS evidence must classify an undefined process result as a launch failure'
  );
  assert.match(
    readTrailerSection,
    /ClearErrors[\s\S]*ExecWait[\s\S]*IfErrors trailer_exec_error/,
    'NSIS must inspect the ExecWait error flag before trusting its output variable'
  );
  assert.doesNotMatch(
    nsiSource,
    /-ExecutablePath "\$EXEPATH"/,
    'NSIS must not rely on the ambiguous EXEPATH variable for trailer validation'
  );
});

test('Windows personalized EXE evidence must traverse the real HTTP download contract', () => {
  const lane = readText('tests/e2e/ci/run-windows-personalized-offline-installer-e2e.ps1');
  for (const marker of [
    'Get-SafeFailureCode',
    'Get-SafeCanaryFailureCode',
    'downloadStatus',
    'replayStatus',
  ]) {
    assert.ok(lane.includes(marker), `personalized HTTP-to-EXE lane should include ${marker}`);
  }

  const physicalExeBody = extractFunctionBody(lane, 'Invoke-PhysicalExeE2E');
  assert.match(
    physicalExeBody,
    /run-windows-offline-installer-exe\.ps1/,
    'the physical EXE branch must invoke the canonical EXE runner'
  );
  for (const field of [
    'trailerValidated',
    'payloadManifestValidated',
    'pendingStateObserved',
    'pendingStateCleared',
  ]) {
    assert.match(
      physicalExeBody,
      new RegExp(`\\$evidence\\.${field}\\s+-ne\\s+\\$true`),
      `the physical EXE branch must require ${field} from the canonical evidence`
    );
  }
  const physicalBranchStart = lane.indexOf('if (-not $GenerateOnly) {');
  const physicalBranchEnd = lane.indexOf('else {', physicalBranchStart);
  assert.ok(
    physicalBranchStart >= 0 && physicalBranchEnd > physicalBranchStart,
    'the physical EXE branch must remain guarded by -not $GenerateOnly'
  );
  assert.match(
    lane.slice(physicalBranchStart, physicalBranchEnd),
    /Invoke-PhysicalExeE2E -ExecutablePath \$httpEvidence\.downloadPath -ClassroomId \(\[string\]\$scenario\.classroom\.id\)/,
    'the physical EXE branch must call Invoke-PhysicalExeE2E for the downloaded executable'
  );

  assert.match(
    lane,
    /downloadSha256[\s\S]*Get-FileHash[\s\S]*downloadSize/,
    'the lane must verify the persisted download bytes independently'
  );
  assert.match(
    lane,
    /failureCode\s*=\s*\$failureCode/,
    'personalized HTTP-to-EXE failure evidence must expose only a bounded code'
  );
  assert.match(
    lane,
    /\$script:CanaryFailureCode\s*=\s*\$safeCanaryCode[\s\S]*throw 'canary-failed'/,
    'the outer PowerShell catch must preserve the child canary code without raw diagnostics'
  );
  assert.match(
    lane,
    /function Get-SafeApiFailureCode[\s\S]*switch -Regex[\s\S]*api-template-not-ready[\s\S]*api-port-in-use/,
    'API startup failures must be reduced to bounded diagnostic codes without exposing logs'
  );
  assert.match(
    lane,
    /Wait-ForApi[\s\S]*FailureLogPaths[\s\S]*Get-SafeApiFailureCode/,
    'API readiness failures must use bounded diagnostics from the private child logs'
  );

  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const jobNames = Object.keys(workflow.jobs ?? {});
  const templateJob = getJob(workflow, 'windows-offline-template', 'release-scripts.yml');
  const personalizedJob = getJob(workflow, 'windows-personalized-http-e2e', 'release-scripts.yml');
  const templateJobIndex = jobNames.indexOf('windows-offline-template');
  const personalizedJobIndex = jobNames.indexOf('windows-personalized-http-e2e');
  const releaseJobIndex = jobNames.indexOf('release');
  assert.ok(templateJobIndex >= 0);
  assert.ok(personalizedJobIndex > templateJobIndex);
  assert.ok(releaseJobIndex > personalizedJobIndex);
  assertNoYamlValueMatches(
    templateJob,
    'Execute personalized HTTP download-to-EXE E2E',
    'the HTTP-to-EXE lane must not run after the policy-changing physical lane'
  );
  assert.deepEqual(getRunsOn(personalizedJob), ['windows-2025']);
  assert.ok(getJobNeeds(personalizedJob).includes('windows-offline-template'));
  assert.ok(getUsedActions(personalizedJob).includes('actions/download-artifact@v7'));
  assert.ok(
    findStep(
      personalizedJob,
      (step) =>
        step?.uses === 'actions/download-artifact@v7' &&
        step?.with?.name === 'windows-offline-template'
    ),
    'the HTTP-to-EXE lane must use a fresh Windows runner and the pinned template artifact'
  );
  const workflowScalars = collectYamlScalars(workflow).map((scalar) => scalar.value);
  for (const marker of [
    'Execute personalized HTTP download-to-EXE E2E',
    'Upload personalized HTTP-to-EXE E2E evidence',
  ]) {
    assert.ok(
      workflowScalars.some((value) => value.includes(marker)),
      `release workflow should include ${marker}`
    );
  }
});

test('NSIS resolves one native Windows PowerShell path from the launcher process context', () => {
  const nsiSource = readText('windows/offline-installer/OpenPath-Windows-Setup.nsi');
  const resolver = nsiSource.slice(
    nsiSource.indexOf('Function ResolveNativeWindowsPowerShell'),
    nsiSource.indexOf('FunctionEnd', nsiSource.indexOf('Function ResolveNativeWindowsPowerShell'))
  );

  assert.match(
    resolver,
    /IsWow64Process\(p -1, \*i \.r0\)i \.r1/,
    'the launcher must inspect whether its own process is running under WOW64'
  );
  assert.match(
    resolver,
    /StrCmp \$0 "0" native_powershell_same_bitness/,
    'Sysnative must be selected only for a WOW64 launcher process'
  );
  assert.match(
    resolver,
    /StrCpy \$NativePowerShellPath "\$WINDIR\\Sysnative\\WindowsPowerShell\\v1\.0\\powershell\.exe"/,
    'a WOW64 launcher on x64 Windows must cross redirection through Sysnative explicitly'
  );
  assert.match(
    resolver,
    /native_powershell_same_bitness:[\s\S]*StrCpy \$NativePowerShellPath "\$SYSDIR\\WindowsPowerShell\\v1\.0\\powershell\.exe"/,
    'a native launcher context must use its native system directory without Sysnative'
  );
  assert.match(
    resolver,
    /GetFileAttributesW\(w "\$NativePowerShellPath"\)[\s\S]*IntCmp \$2 -1 native_powershell_missing[\s\S]*IntOp \$3 \$2 & 0x10[\s\S]*IntCmp \$3 0 native_powershell_ready/,
    'the resolved absolute shell must be a real file before either child is launched'
  );
  assert.match(
    resolver,
    /native_powershell_context_error:[\s\S]*SetErrorLevel 12[\s\S]*Abort/,
    'an unknown launcher context must fail closed with a precise installer exit code'
  );
  assert.match(
    resolver,
    /native_powershell_missing:[\s\S]*SetErrorLevel 12[\s\S]*Abort/,
    'a missing native shell must fail closed instead of falling back to 32-bit PowerShell'
  );
  assert.match(
    readText('tests/e2e/ci/run-windows-offline-installer-exe.ps1'),
    /5\s*\{[\s\S]*native-powershell-context-error[\s\S]*native-powershell-missing/,
    'the evidence reader must preserve both fail-closed native shell selection reasons'
  );
  assert.doesNotMatch(
    resolver,
    /SearchPath|GetFullPathName/,
    'the shell path must not be discovered through a user-influenceable search path'
  );

  const invocations = [...nsiSource.matchAll(/ExecWait '"\$NativePowerShellPath"([^']*)' \$[01]/g)];
  assert.equal(invocations.length, 2, 'trailer validation and installation must share one shell');
  for (const [, argumentsText] of invocations) {
    assert.match(argumentsText, / -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "/);
  }
  assert.match(invocations[0][1], /-File "\$INSTDIR\\scripts\\Read-Trailer\.ps1"/);
  assert.match(invocations[1][1], /-File "\$INSTDIR\\Install-OpenPath\.ps1"/);
  assert.match(invocations[1][1], /-FailureStatusPath /);
  assert.match(invocations[1][1], /-Unattended/);
});

test('NSIS asks before disabling Smart App Control and keeps silent installs explicit (Phase 8e E2)', () => {
  const nsiSource = readText('windows/offline-installer/OpenPath-Windows-Setup.nsi');

  // The 32-bit launcher reads HKLM\SYSTEM directly: the subtree is not
  // WOW64-redirected, so no SetRegView instruction may appear.
  assert.doesNotMatch(nsiSource, /^\s*SetRegView/m);
  assert.match(
    nsiSource,
    /ReadRegDWORD \$SacPolicyState HKLM "SYSTEM\\CurrentControlSet\\Control\\CI\\Policy" "VerifiedAndReputablePolicyState"/
  );

  // The Smart App Control yes/no dialog only exists in the 1 (enforcement) /
  // 2 (evaluation) branch, defaults to No and never runs in silent installs.
  // A second yes/no prompt is the schemaVersion 2 offline-deferral question.
  assert.equal((nsiSource.match(/MessageBox MB_YESNO/g) || []).length, 2);
  assert.match(
    nsiSource,
    /MessageBox MB_YESNO\|MB_ICONQUESTION\|MB_DEFBUTTON1 "No se pudo contactar con el servidor\./,
    'interactive offline fallback must ask before deferring enrollment'
  );
  const strcmpOne = nsiSource.indexOf('StrCmp $SacPolicyState "1"');
  const strcmpTwo = nsiSource.indexOf('StrCmp $SacPolicyState "2"');
  const messageBox = nsiSource.indexOf('MessageBox MB_YESNO|MB_ICONQUESTION|MB_DEFBUTTON2');
  const doneLabel = nsiSource.indexOf('smart_app_control_done:');
  assert.ok(strcmpOne > 0 && strcmpTwo > strcmpOne, 'both policy states must reach the decision');
  assert.ok(
    messageBox > strcmpTwo && doneLabel > messageBox,
    'the dialog belongs to the 1/2 branch only'
  );
  assert.match(nsiSource, /MessageBox MB_YESNO\|MB_ICONQUESTION\|MB_DEFBUTTON2/);
  assert.match(nsiSource, /IDNO smart_app_control_done/);
  assert.match(nsiSource, /IfSilent smart_app_control_done/);

  // Silent installs pass the child flag only when the command line asked for
  // it; the option itself is the explicit administrator decision.
  assert.match(nsiSource, /\$\{GetOptions\} \$CommandLineParameters "\/DisableSmartAppControl"/);
  assert.match(nsiSource, /StrCpy \$SmartAppControlArgument " -DisableSmartAppControl"/);
  assert.match(nsiSource, /Call ResolveSmartAppControlDecision/);
  const invocation =
    /ExecWait '"\$NativePowerShellPath"[^']*-Unattended\$SmartAppControlArgument' \$1/.exec(
      nsiSource
    );
  assert.ok(invocation, 'the installer child receives the explicit SAC flag only when decided');
});

test('physical personalized-EXE lane asserts architecture and LocalAccounts inside the installer child', () => {
  const executableLane = readText('tests/e2e/ci/run-windows-offline-installer-exe.ps1');

  assert.match(
    executableLane,
    /installerChildPowerShellArchitecture[\s\S]*64-bit/,
    'the physical lane must require the architecture reported by the real installer child'
  );
  assert.match(
    executableLane,
    /installerChildLocalAccountsCapability[\s\S]*available/,
    'the physical lane must require LocalAccounts capability reported by the real installer child'
  );
  assert.doesNotMatch(
    executableLane,
    /Get-Command\s+(?:-Name\s+)?Get-LocalGroup/,
    'the harness process must not substitute its own LocalAccounts observation for the child result'
  );
  assert.match(
    executableLane,
    /Get-InstallerTransportRoots[\s\S]*GetTempPath\(\)[\s\S]*Join-Path \$env:WINDIR 'Temp'/,
    'the harness must inspect both trusted TEMP roots used across an elevation boundary'
  );
  assert.match(
    executableLane,
    /Resolve-InstallerTransportPath -FileName "\$transportNamePrefix-installer-runtime\.json"/,
    'the child runtime observation must be resolved by its exact bounded file name'
  );
});

test('canonical personalized-EXE lane owns a real disposable standard target lifecycle', () => {
  const executableLane = readText('tests/e2e/ci/run-windows-offline-installer-exe.ps1');
  const targetHelper = readText('tests/e2e/ci/DisposableWindowsTarget.psm1');

  assert.match(targetHelper, /CreateProfile[\s\S]*Win32_UserProfile[\s\S]*Special/);
  assert.match(
    executableLane,
    /New-OpenPathDisposableStandardTarget[\s\S]*Start-Process[\s\S]*Assert-OpenPathPreparedTargetInstalled/
  );
  assert.match(
    executableLane,
    /Invoke-OpenPathInstalledBoundaryProbes\s+-Target\s+\$disposableTarget/
  );
  assert.match(targetHelper, /Invoke-StudentExecutableTaskProbe[\s\S]*-StudentSid\s+\$Target\.Sid/);
  assert.match(
    targetHelper,
    /Canonical Firefox allow[\s\S]*-CreateProfile[\s\S]*-MarkerPath \$studentFirefoxProfile/,
    'the approved Firefox probe must prove a deterministic student-side browser action'
  );
  assert.match(targetHelper, /Invoke-OpenPathNativePolicyProbe/);
  assert.match(targetHelper, /System32[\\/]WindowsPowerShell[\\/]v1\.0[\\/]powershell\.exe/);
  assert.match(
    readText('tests/e2e/ci/Test-InstalledBoundaryNative.ps1'),
    /Assert-InstalledOpenPathBrowserBoundaryAppControl[\s\S]*Get-AppLockerPolicy -Effective[\s\S]*Test-AppLockerPolicy/
  );
  assert.match(executableLane, /finally[\s\S]*Remove-OpenPathDisposableStandardTarget/);
  assert.match(executableLane, /boundary-\[a-z0-9-\][\s\S]*failureDetailCode/);
  assert.match(
    executableLane,
    /Get-OpenPathDisposableBoundaryFailureEvidence[\s\S]*boundaryFailureEvidence\s*=\s*\$initialBoundaryEvidence/,
    'all boundary failures, including approved-browser failures, must retain bounded runtime evidence'
  );
  assert.match(
    executableLane,
    /OpenPathWatchdogBoundaryEvidence[\s\S]*watchdogBoundaryEvidence\s*=\s*\$watchdogBoundaryEvidence/,
    'watchdog failures must project their bounded task observation into the main failure artifact'
  );
  assert.doesNotMatch(
    executableLane,
    /Password\s*=\s*\$disposableTarget\.Password/,
    'serialized evidence must never contain the ephemeral credential'
  );
});

test('canonical personalized-EXE lane proves a profileless install before first-login probes', () => {
  const targetHelper = readText('tests/e2e/ci/DisposableWindowsTarget.psm1');
  const executableLane = readText('tests/e2e/ci/run-windows-offline-installer-exe.ps1');
  assert.match(targetHelper, /disposable-target-user-missing/);
  assert.match(targetHelper, /disposable-target-profile-unexpectedly-materialized/);
  assert.match(
    targetHelper,
    /Export-ModuleMember -Function [^\r\n]*Initialize-OpenPathDisposableTargetProfile/,
    'the EXE lane must be able to call the post-install first-login profile helper'
  );
  assert.match(
    executableLane,
    /New-OpenPathDisposableStandardTarget[^\r\n]*-MaterializeProfile \$false/
  );
  assert.match(executableLane, /Assert-OpenPathDisposableTarget[^\r\n]*-ProfileExpectation Absent/);
  assert.match(executableLane, /appControlCommitState[^\r\n]*committed/);
  assert.match(
    executableLane,
    /profileless-appcontrol-not-committed[\s\S]*Initialize-OpenPathDisposableTargetProfile[\s\S]*Invoke-OpenPathInstalledBoundaryProbes/,
    'the lane must verify installer acceptance before materializing the first-login profile or running enforcement probes'
  );
});

test('real NSIS failures preserve bounded structured AppControl diagnosis', () => {
  const installer = readText('windows/Install-OpenPath.ps1');
  const offlineModule = readText('windows/lib/install/Installer.Offline.ps1');
  const nsiSource = readText('windows/offline-installer/OpenPath-Windows-Setup.nsi');

  assert.match(
    installer,
    /\[string\]\$FailureStatusPath = ""/,
    'the offline entrypoint should accept an optional safe failure-phase output path'
  );
  assert.match(
    installer,
    /Write-OpenPathInstallerFailureStatus[\s\S]*AppControlDiagnostic/,
    'installer failures should include the bounded first AppControl observation'
  );
  assert.match(
    installer,
    /function Get-OpenPathInstallerFailurePhase[\s\S]*\$phase -notin @\('acrylic-install-local', 'enrollment-save-pending'\)[\s\S]*\$candidate[\s\S]*return \$candidate/,
    'installer failures should preserve bounded subphases without masking later phases'
  );
  assert.match(
    nsiSource,
    /-FailureStatusPath "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-installer-failure-phase\.txt"/,
    'NSIS should request the bounded failure-phase marker from the existing offline entrypoint'
  );
  assert.match(
    nsiSource,
    /CopyFiles \/SILENT "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-installer-failure-phase\.txt" "\$TEMP"/,
    'NSIS should publish the bounded failure-phase marker to the evidence temp root'
  );
  assert.match(
    nsiSource,
    /CopyFiles \/SILENT "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-installer-failure-phase\.txt\.code" "\$TEMP"/,
    'NSIS should publish the bounded failure-code marker to the evidence temp root'
  );
  assert.match(
    nsiSource,
    /CopyFiles \/SILENT "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-installer-failure-phase\.txt\.json" "\$TEMP"/,
    'NSIS should publish the structured installer diagnostic before its private extraction root is deleted'
  );
  assert.match(
    nsiSource,
    /Delete "\$TEMP\\OpenPathOfflineSetup-\$EXEFILE-installer-failure-phase\.txt"/,
    'NSIS should remove a stale installer failure-phase marker before a new run'
  );
  assert.match(
    nsiSource,
    /Delete "\$TEMP\\OpenPathOfflineSetup-\$EXEFILE-installer-failure-phase\.txt\.code"/,
    'NSIS should remove a stale installer failure-code marker before a new run'
  );
  assert.match(
    nsiSource,
    /installer_child_failed:\s+Call ResolveInstallerFailureMessage\s+MessageBox MB_ICONSTOP\|MB_OK "\$InstallerFailureMessage" \/SD IDOK/,
    'NSIS should resolve clear bounded failure messages from status files'
  );
  assert.match(
    nsiSource,
    /Delete "\$TEMP\\OpenPathOfflineSetup-\$EXEFILE-installer-failure-phase\.txt\.json"/,
    'NSIS should remove a stale structured diagnostic before a new run'
  );
  const executableLane = readText('tests/e2e/ci/run-windows-offline-installer-exe.ps1');
  assert.match(
    executableLane,
    /Get-SafeInstallerFailureDiagnostic[\s\S]*reasonCodes[\s\S]*rollbackAttempted[\s\S]*cleanupAttempted/,
    'the E2E lane should validate and retain only the bounded diagnostic schema'
  );
  assert.match(
    executableLane,
    /\(\?:appcontrol_\[a-z0-9_\]\{1,80\}\|strict_\[a-z0-9_\]\{1,80\}\)/,
    'the bounded diagnostic schema must preserve strict AppControl reason codes'
  );
  assert.match(
    executableLane,
    /installerFailureDiagnostic\s*=\s*\$installerFailureDiagnostic/,
    'the final evidence should include the structured first-cause diagnostic'
  );
  assert.match(
    executableLane,
    /\$result = \$failure\s+try \{\s+Write-SafeEvidence[\s\S]*?catch \{[\s\S]*?\$failure \| ConvertTo-Json -Compress\s+exit 1/,
    'a broken evidence sink must not replace the original failure object or exit contract'
  );
  assert.doesNotMatch(
    executableLane,
    /expected\s*=\s*\$appControl\.Expected|observed\s*=\s*\$appControl\.Observed/,
    'the evidence transport must project allowlisted fields instead of copying arbitrary nested diagnostic data'
  );
  assert.match(
    installer,
    /function Set-OpenPathOfflinePayloadFailurePhase[\s\S]*hash-io[\s\S]*runtime\|extension\|pinned\|unknown[\s\S]*command\|parameter\|null\|access\|not-found\|other[\s\S]*\$Matches\[1\][\s\S]*offline-payload-verification-\$suffix/,
    'payload failures should expose only a bounded verification category for diagnosis'
  );
  assert.match(
    installer,
    /Set-OpenPathOfflinePayloadFailurePhase -ErrorRecord \$_/,
    'payload verification should classify its failure before the phase result is returned'
  );
  assert.match(
    offlineModule,
    /ValidatePattern\('\^\(manifest\|entry\|missing\|sha256\|size\|hash-io\|size-io\|io\|failed\)\(-\(repo\|windows\|runtime\|extension\|pinned\|unknown\)\(-\(command\|parameter\|null\|access\|not-found\|other\)\)\?\)\?\$'\)[\s\S]*Offline payload verification failed \[\$Category\]/,
    'payload verification should retain a structured, non-sensitive failure category'
  );
});

test('NSIS stages trailer-reader dependencies before validating the trailer', () => {
  const nsiSource = readText('windows/offline-installer/OpenPath-Windows-Setup.nsi');
  const readTrailerSection = nsiSource.slice(
    nsiSource.indexOf('Function ReadOfflineTrailer'),
    nsiSource.indexOf('FunctionEnd', nsiSource.indexOf('Function ReadOfflineTrailer'))
  );

  assert.match(
    readTrailerSection,
    /SetOutPath "\$INSTDIR\\lib\\internal"[\s\S]*File "\/oname=CapabilityStorage\.ps1" "\$\{REPO_ROOT\}\\windows\\lib\\internal\\CapabilityStorage\.ps1"/,
    'trailer validation must have its ACL dependency before the first NSIS section runs'
  );
  assert.match(
    readTrailerSection,
    /SetOutPath "\$INSTDIR\\lib\\install"[\s\S]*File "\/oname=Installer\.Offline\.ps1" "\$\{REPO_ROOT\}\\windows\\lib\\install\\Installer\.Offline\.ps1"/,
    'trailer validation must have its offline config dependency before the first NSIS section runs'
  );
  const trailerReader = readText('windows/offline-installer/scripts/Read-Trailer.ps1');
  assert.match(
    trailerReader,
    /\[string\]\$StatusPath/,
    'the trailer reader must accept an optional diagnostic marker path'
  );
  assert.match(
    trailerReader,
    /WriteAllBytes\([\s\S]*\$StatusPath[\s\S]*\[byte\[\]\]/,
    'the trailer reader diagnostic must be a bounded binary marker'
  );
  assert.match(
    trailerReader,
    /offlineModuleCandidates[\s\S]*Join-Path \$PSScriptRoot '\.\.\\lib\\install\\Installer\.Offline\.ps1'/,
    'trailer reader must resolve dependencies from the extracted installer root'
  );
  assert.match(
    readTrailerSection,
    /-StatusPath "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-trailer-status\.txt"/,
    'NSIS must keep the trailer marker private until the child has finished'
  );
  assert.match(
    readTrailerSection,
    /ExecWait[\s\S]*IfFileExists "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-trailer-status\.txt" trailer_marker_present trailer_marker_missing[\s\S]*CopyFiles \/SILENT "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-trailer-status\.txt" "\$TEMP"[\s\S]*IfFileExists "\$INSTDIR\\offline-config\.json"/,
    'NSIS must publish only the bounded trailer marker before deciding the output result'
  );
  assert.match(
    readTrailerSection,
    /IfFileExists "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-trailer-status\.txt" trailer_marker_present trailer_marker_missing/,
    'NSIS must preserve a bounded marker-state diagnostic when the child exits'
  );
  assert.match(
    readTrailerSection,
    /CopyFiles \/SILENT "\$EXEDIR\\\$EXEFILE" "\$INSTDIR"[\s\S]*-ExecutablePath "\$INSTDIR\\\$EXEFILE"/,
    'NSIS must validate a temporary copy because the running executable can be locked for sharing'
  );
});

test('standalone Docker provisions the pinned template before exposing the API', () => {
  const compose = readYamlFile('api/docker-compose.yml');
  const provision = compose.services?.['windows-offline-installer-provision'];
  const api = compose.services?.api;
  const runtimeTemplateDir = '/app/var/windows-offline-installer/templates';
  const runtimeArtifactsDir = '/app/var/windows-offline-installer/artifacts';

  assert.ok(provision && typeof provision === 'object', 'compose should define the provisioner');
  assert.ok(api && typeof api === 'object', 'compose should define the api service');
  const provisionCommand = Array.isArray(provision.command)
    ? provision.command.join('\n')
    : String(provision.command ?? '');
  assert.ok(provisionCommand.includes('node dist/scripts/provision-windows-offline-installer.js'));
  assert.ok(provisionCommand.includes('--verify-only'));
  assert.equal(
    api.depends_on?.['windows-offline-installer-provision']?.condition,
    'service_completed_successfully'
  );
  for (const service of [provision, api]) {
    assert.equal(serviceEnv(service, 'OPENPATH_WINDOWS_OFFLINE_TEMPLATE_DIR'), runtimeTemplateDir);
    assert.equal(
      serviceEnv(service, 'OPENPATH_WINDOWS_OFFLINE_ARTIFACTS_DIR'),
      runtimeArtifactsDir
    );
  }

  for (const pin of [
    'OPENPATH_WINDOWS_OFFLINE_TEMPLATE_VERSION',
    'OPENPATH_WINDOWS_OFFLINE_TEMPLATE_COMMIT',
    'OPENPATH_WINDOWS_OFFLINE_TEMPLATE_SHA256',
    'OPENPATH_WINDOWS_OFFLINE_TEMPLATE_RELEASE_TAG',
  ]) {
    for (const service of [provision, api]) {
      assert.ok(
        String(serviceEnv(service, pin) ?? '').includes(`\${${pin}:?`),
        `${pin} must be required for both provisioner and API`
      );
    }
  }
  const retentionEntries = Object.values(compose.services ?? {}).flatMap((service) =>
    Array.isArray(service?.environment)
      ? service.environment.filter(
          (entry) =>
            entry ===
            'OPENPATH_WINDOWS_OFFLINE_ARTIFACT_RETENTION_HOURS=${OPENPATH_WINDOWS_OFFLINE_ARTIFACT_RETENTION_HOURS:-24}'
        )
      : []
  );
  assert.equal(
    retentionEntries.length,
    2,
    'provisioner and API must receive the same bounded artifact retention setting'
  );

  assert.ok(
    provision.volumes?.includes(`windows_offline_installer_templates:${runtimeTemplateDir}`),
    'the provisioner must mount the template volume read-write'
  );
  assert.ok(
    api.volumes?.includes(`windows_offline_installer_templates:${runtimeTemplateDir}:ro`),
    'the API must mount the template volume read-only'
  );
  assert.ok(
    api.volumes?.includes(`windows_offline_installer_artifacts:${runtimeArtifactsDir}`),
    'the API must mount the persistent artifact volume'
  );
  const dockerfile = readText('api/Dockerfile');
  assert.match(
    dockerfile,
    /HEALTHCHECK[\s\S]*127\.0\.0\.1:3000\/ready|HEALTHCHECK[\s\S]*localhost:3000\/ready/
  );
  assert.doesNotMatch(dockerfile, /HEALTHCHECK[\s\S]*\/health/);
  assert.match(
    dockerfile,
    /chmod 0700 \/app\/var\/windows-offline-installer\/artifacts/,
    'the artifact volume must be private to the runtime user'
  );
  assert.equal(
    serviceEnv(api, 'PUBLIC_URL'),
    '${PUBLIC_URL:?PUBLIC_URL is required for public installer links}'
  );
  const healthcheck = Array.isArray(api.healthcheck?.test)
    ? api.healthcheck.test.join(' ')
    : String(api.healthcheck?.test ?? '');
  assert.ok(
    healthcheck.includes('127.0.0.1:3000/ready'),
    'Docker must use the readiness endpoint rather than liveness'
  );
  assert.ok(
    !healthcheck.includes('127.0.0.1:3000/health'),
    'Docker healthcheck must not classify liveness as readiness'
  );

  const docs = readText('docs/windows-offline-installer.md');
  assert.match(docs, /docker compose(?: -f api\/docker-compose\.yml)? up/);
  assert.match(docs, /provision.*before.*traffic|before.*provision.*traffic/i);
  assert.match(docs, /read-only|:ro/i);
  assert.match(docs, /persistent|volume/i);
});

test('release template workflow prepares signed Firefox artifacts through the canonical action', () => {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const templateJob = getJob(workflow, 'windows-offline-template', 'release-scripts.yml');
  const buildStep = requireStep(templateJob, 'Build Firefox extension artifacts');
  const prepareStep = requireStep(templateJob, 'Prepare AMO-signed Firefox release artifacts');

  assert.ok(
    buildStep.run.includes('npm run build --workspace=@openpath/firefox-extension'),
    'template workflow must build the Firefox extension first'
  );
  assertStepOrder(
    templateJob,
    'Build Firefox extension artifacts',
    'Prepare AMO-signed Firefox release artifacts',
    'template workflow must prepare signed artifacts after building the extension'
  );
  assertNoYamlValueMatches(
    workflow,
    'npm run build:firefox-release --workspace=@openpath/firefox-extension',
    'template workflow must not run the signed-artifact bundler before AMO signing'
  );
  assert.equal(prepareStep.uses, './.github/actions/prepare-firefox-release-artifacts');
  assert.equal(prepareStep.with?.['web-ext-api-key'], '${{ secrets.WEB_EXT_API_KEY }}');
  assert.equal(prepareStep.with?.['web-ext-api-secret'], '${{ secrets.WEB_EXT_API_SECRET }}');
  assertNoYamlValueMatches(
    workflow,
    /OPENPATH_CHROMIUM|build:chromium-managed/,
    'template workflow must not build a Chromium extension: OpenPath ships none'
  );
});

test('release workflow gates on a PolicyConverter contrast over identical payload bytes', () => {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const templateJob = getJob(workflow, 'windows-offline-template', 'release-scripts.yml');
  const contrastJob = getJob(workflow, 'policy-converter-contrast', 'release-scripts.yml');
  const prepareStep = requireStep(templateJob, 'Prepare PolicyConverter contrast inputs');
  const uploadStep = requireStep(templateJob, 'Upload PolicyConverter contrast inputs');
  const contrastRunStep = requireStep(
    contrastJob,
    'Run PolicyConverter contrast in an independent guest'
  );
  const uploadEvidenceStep = requireStep(contrastJob, 'Upload PolicyConverter contrast evidence');

  assertStepOrder(
    templateJob,
    'Validate personalized trailer with PowerShell',
    'Upload PolicyConverter contrast inputs',
    'contrast input upload must follow personalized trailer validation'
  );
  assert.equal(uploadStep.with?.name, 'windows-policy-converter-contrast-inputs');
  assert.equal(
    templateJob.outputs?.['contrast-artifact-id'],
    '${{ steps.contrast-input-upload.outputs.artifact-id }}'
  );
  assert.ok(prepareStep.run.includes('probePayloadSha256'));
  assert.ok(prepareStep.run.includes('executableSha256'));
  assert.deepEqual(
    getJobNeeds(contrastJob),
    ['resolve-release-reuse', 'windows-offline-template', 'windows-personalized-http-e2e'],
    'contrast must not wait for windows-desktop-survival'
  );
  assert.match(
    String(contrastJob.if ?? ''),
    /needs\.windows-offline-template\.result == 'success'[\s\S]*needs\.windows-personalized-http-e2e\.result == 'success'/
  );
  assert.ok(
    !String(contrastJob.if ?? '').includes('windows-desktop-survival'),
    'contrast must run alongside desktop survival, not after it'
  );
  assert.deepEqual(
    contrastJob.strategy?.matrix?.mode,
    ['Untouched', 'Started'],
    'both contrast modes must run in the matrix'
  );
  assert.ok(contrastRunStep.run.includes('-SuiteKind PolicyConverterContrast'));
  assert.ok(contrastRunStep.run.includes("-PolicyConverterMode '${{ matrix.mode }}'"));
  assert.equal(
    contrastJob.strategy?.['fail-fast'],
    false,
    'one contrast mode failure must not cancel the other mode'
  );
  assert.equal(
    Object.hasOwn(contrastJob.strategy ?? {}, 'max-parallel'),
    false,
    'both contrast modes must run in parallel on independent hosted Windows VMs'
  );
  for (const step of getAllSteps(workflow)) {
    assert.notEqual(
      step?.['continue-on-error'],
      true,
      'contrast failures must fail the matrix rather than being converted into diagnostic-only success'
    );
  }
  for (const job of Object.values(workflow.jobs ?? {})) {
    assert.notEqual(
      job?.['continue-on-error'],
      true,
      'contrast failures must fail the matrix rather than being converted into diagnostic-only success'
    );
  }
  assert.ok(contrastRunStep.run.includes('run-windows-policy-converter-contrast.ps1'));
  assert.equal(uploadEvidenceStep.if, 'always()');
  assert.ok(Object.hasOwn(workflow.jobs ?? {}, 'policy-converter-contrast-bundle'));
  assert.match(
    String(uploadEvidenceStep.with?.name ?? ''),
    /^windows-policy-converter-contrast-.+-evidence-\$\{\{ github\.run_id \}\}-\$\{\{ github\.run_attempt \}\}$/
  );
  assert.notEqual(prepareStep['continue-on-error'], true);
  assert.equal(uploadStep.if, "steps.contrast-inputs.outcome == 'success'");
  assert.notEqual(uploadStep['continue-on-error'], true);
  assert.equal(uploadStep.with?.['if-no-files-found'], 'error');
  assertNoYamlValueMatches(
    workflow,
    'Upload personalized NSIS E2E evidence',
    'the release workflow must not claim personalized NSIS E2E evidence'
  );
});

test('canonical Windows release gate runs fail-closed for skipped jobs and missing EXE evidence', () => {
  const workflow = readWorkflow('.github/workflows/release-scripts.yml');
  const gate = getJob(workflow, 'release-scripts-success', 'release-scripts.yml');
  const gateRun = requireStep(gate, 'Require the complete canonical release chain').run;

  assert.equal(gate.if, '${{ always() }}');
  for (const job of [
    'windows-offline-template',
    'policy-converter-contrast',
    'policy-converter-contrast-bundle',
    'windows-personalized-http-e2e',
    'windows-desktop-survival',
    'release',
  ]) {
    assert.ok(
      gateRun.includes(`needs.${job}.result }}" != "success"`),
      `release gate must fail closed when ${job} is not successful`
    );
  }
  const desktopJob = getJob(workflow, 'windows-desktop-survival', 'release-scripts.yml');
  const evidenceUpload = requireStep(desktopJob, 'Upload Windows Desktop Survival evidence');
  assert.equal(evidenceUpload.with?.['if-no-files-found'], 'error');
  const personalizedJob = getJob(workflow, 'windows-personalized-http-e2e', 'release-scripts.yml');
  const candidateUpload = requireStep(personalizedJob, 'Upload exact HTTP-generated candidate');
  assert.equal(candidateUpload.with?.['if-no-files-found'], 'error');
  assertNoYamlValueMatches(
    workflow,
    'Upload personalized NSIS E2E evidence',
    'the release workflow must not claim personalized NSIS E2E evidence'
  );
});

test('PolicyConverter contrast transports child paths through an encoded environment-bound command', () => {
  const wrapper = readText('tests/e2e/ci/run-windows-policy-converter-contrast.ps1');
  assert.match(wrapper, /OPENPATH_CONTRAST_EXECUTABLE/);
  assert.match(wrapper, /ToBase64String\(\[Text\.Encoding\]::Unicode\.GetBytes\(\$command\)\)/);
  assert.match(wrapper, /'-EncodedCommand',\$encoded/);
  assert.doesNotMatch(wrapper, /ArgumentList[^\n]*\$ExecutablePath/);
});

test('NSIS warns when this Windows loads AppLocker without enforcing it', () => {
  const nsiSource = readText('windows/offline-installer/OpenPath-Windows-Setup.nsi');
  const installer = readText('windows/Install-OpenPath.ps1');

  assert.match(
    nsiSource,
    /ExecWait '"\$NativePowerShellPath"[^']*-File "\$INSTDIR\\Install-OpenPath\.ps1"[^']*-WarningStatusPath "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-installer-warning\.txt"[^']*' \$1/,
    'the installer must receive a warning status path from the launcher'
  );
  // The warning dialog only runs on a successful (or enrollment-pending) child exit, compares a bounded
  // code (never free text from the child) and never blocks silent installs.
  assert.match(
    nsiSource,
    /StrCmp \$1 0 installer_done installer_check_pending[\s\S]*installer_done:[\s\S]*?StrCmp \$R3 "appcontrol_edition_not_enforced" 0 installer_warning_done\s+MessageBox MB_ICONEXCLAMATION\|MB_OK "[^"]*does not enforce AppLocker[^"]*" \/SD IDOK\s+installer_warning_done:\s+SectionEnd/
  );
  assert.match(
    nsiSource,
    /CopyFiles \/SILENT "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-installer-warning\.txt" "\$TEMP"/
  );
  assert.match(installer, /\[string\]\$WarningStatusPath = ""/);
  assert.match(
    installer,
    /Invoke-OpenPathPlannedWarningPhase -Name 'app-control-edition-notice'[\s\S]*?Set-Content -LiteralPath \$WarningStatusPath -Value 'appcontrol_edition_not_enforced'/
  );
});

test('NSIS publishes each child diagnostic only when the child wrote it', () => {
  const nsiSource = readText('windows/offline-installer/OpenPath-Windows-Setup.nsi');
  const runInstallerSection =
    nsiSource.match(/Section "RunInstaller"[\s\S]*?SectionEnd/)?.[0] ?? '';
  const copies = [
    ...runInstallerSection.matchAll(/^[ \t]*CopyFiles \/SILENT ("[^"\n]+") "\$TEMP"$/gmu),
  ].map((match) => match[1]);

  assert.equal(copies.length, 5, 'the five child diagnostics should still be published');
  // NSIS prints "Copy failed" for a missing source, so a clean install would
  // look broken: most of these files exist only after a failure or a warning.
  for (const source of copies) {
    assert.ok(
      runInstallerSection
        .replace(/\r\n/g, '\n')
        .replace(/^[ \t]+/gmu, '')
        .includes(
          `\${If} \${FileExists} ${source}\nCopyFiles /SILENT ${source} "$TEMP"\n\${EndIf}\n`
        ),
      `${source} should be copied only when it exists`
    );
  }
});

test('Windows personalized EXE lane generates the reusable v2 installer as an admin', () => {
  const lane = readText('tests/e2e/ci/run-windows-personalized-offline-installer-e2e.ps1');
  const canaryBody = extractFunctionBody(lane, 'Invoke-RealHttpCanary');
  assert.match(
    canaryBody,
    /\$env:OPENPATH_CANARY_ACCESS_TOKEN = \[string\]\$Scenario\.auth\.admin\.accessToken/,
    'installer generation is admin-only since reusable v2 installers'
  );
  assert.doesNotMatch(
    canaryBody,
    /\$env:OPENPATH_CANARY_CLASSROOM_ID\s*=/,
    'a reusable v2 installer is generated without a classroom'
  );

  const contractBody = extractFunctionBody(lane, 'Get-SafeCanaryContractFailureCode');
  assert.match(contractBody, /\$Evidence\.reusable -ne \$true/);
  assert.match(
    contractBody,
    /\$Evidence\.replayStatus -ne 200/,
    'a reusable reference must keep serving the same bytes, not turn 410'
  );

  const generateOnlyStart = lane.indexOf("$script:CurrentStage = 'generate-only-descriptor'");
  assert.ok(generateOnlyStart >= 0);
  assert.match(
    lane.slice(generateOnlyStart),
    /-SchemaVersionPath \$trailerSchemaPath[\s\S]*-ne '2'[\s\S]*throw 'generated-trailer-not-v2'/,
    'the generated executable must carry a schemaVersion 2 trailer'
  );

  assert.match(
    lane,
    /if \(-not \$GenerateOnly\) \{\s*throw 'physical-exe-v2-unsupported'/,
    'physical mode must fail fast: its canonical EXE lane still expects a v1 classroom trailer'
  );
});

// NSIS runs sections on a worker thread inside the InstFiles page, whose Back
// and Next buttons are disabled. An nsDialogs page created from there is never
// shown and nsDialogs::Show never returns, so the installer freezes with only
// Cancel/Close visible and disabled. Interactive input must be a registered
// custom page placed before InstFiles, and no section may reach nsDialogs.
function parseNsisBlocks(source, opener, closer) {
  const blocks = new Map();
  const pattern = new RegExp(`^\\s*${opener}\\s+("?)([^"\\s]+)\\1[^\\n]*$`, 'gmu');
  for (const match of source.matchAll(pattern)) {
    const start = match.index + match[0].length;
    const end = source.indexOf(closer, start);
    assert.ok(end > start, `NSIS ${opener} ${match[2]} must be closed by ${closer}`);
    blocks.set(match[2], source.slice(start, end));
  }
  return blocks;
}

function functionsReachableFrom(bodies, functions) {
  const reached = new Set();
  const queue = [...bodies];
  while (queue.length > 0) {
    const body = queue.shift();
    for (const call of body.matchAll(/^\s*Call\s+([A-Za-z_][\w.]*)/gmu)) {
      const name = call[1];
      if (!reached.has(name) && functions.has(name)) {
        reached.add(name);
        queue.push(functions.get(name));
      }
    }
  }
  return reached;
}

test('NSIS collects the enrollment PIN on a custom page before InstFiles, never from a section', () => {
  const nsiSource = readText('windows/offline-installer/OpenPath-Windows-Setup.nsi');
  const functions = parseNsisBlocks(nsiSource, 'Function', 'FunctionEnd');
  const sections = parseNsisBlocks(nsiSource, 'Section', 'SectionEnd');

  assert.match(
    nsiSource,
    /^!pragma warning error 6010$/mu,
    'an unreferenced NSIS function (such as an unregistered page callback) must fail the build'
  );
  const customPage = nsiSource.match(/^Page custom (\w+) (\w+)\s*$/mu);
  assert.ok(customPage, 'the PIN prompt must be a registered custom page with a leave callback');
  const [, createFunction, leaveFunction] = customPage;
  assert.ok(
    functions.has(createFunction),
    `custom page create function ${createFunction} must exist`
  );
  assert.ok(functions.has(leaveFunction), `custom page leave function ${leaveFunction} must exist`);
  assert.ok(
    nsiSource.indexOf(customPage[0]) < nsiSource.search(/^Page InstFiles\s*$/mu),
    'the PIN page must come before InstFiles so its Install button can leave it'
  );
  assert.match(
    functions.get(createFunction),
    /nsDialogs::Create 1018[\s\S]*nsDialogs::Show/u,
    'the custom page create function must build and show the PIN dialog'
  );
  assert.match(
    functions.get(leaveFunction),
    /\$\{NSD_GetText\} \$EnrollmentPinInputControl \$EnrollmentPinValue/u,
    'the leave callback must read the typed PIN'
  );

  const nsDialogsUsers = [...functions]
    .filter(([, body]) => /nsDialogs::/u.test(body))
    .map(([name]) => name);
  assert.deepEqual(
    nsDialogsUsers,
    [createFunction],
    'only the custom page create function may use nsDialogs'
  );

  const fromSections = functionsReachableFrom([...sections.values()], functions);
  for (const [name, body] of sections) {
    assert.doesNotMatch(body, /nsDialogs::|NSD_/u, `section ${name} must not build dialogs`);
  }
  for (const name of fromSections) {
    assert.doesNotMatch(
      functions.get(name),
      /nsDialogs::|NSD_/u,
      `function ${name} is reachable from a section and must not build dialogs`
    );
  }
  assert.match(
    functions.get(createFunction),
    /Banner::show[^\n]*\n\s*Call ReadOfflineTrailer\n\s*Banner::destroy/u,
    'the PIN page must show a banner while it reads the trailer, before the window exists'
  );
  const shellInvocations = [...nsiSource.matchAll(/ExecWait '"\$NativePowerShellPath"([^']*)'/gu)];
  assert.equal(
    shellInvocations.length,
    3,
    'trailer, PIN exchange and installation use the native shell'
  );
  for (const [, argumentsText] of shellInvocations) {
    assert.match(
      argumentsText,
      /^ -NoProfile -WindowStyle Hidden /u,
      'PowerShell helpers must not leave a console window over the installer UI'
    );
  }
  assert.ok(!fromSections.has(createFunction), 'no section may call the PIN page create function');
  assert.ok(!fromSections.has(leaveFunction), 'no section may call the PIN page leave function');
});

test('Rust Windows native host builds apply the static CRT config and stage the prebuilt for API delivery', () => {
  const windowsAction = readText('.github/actions/build-rust-windows/action.yml');
  const linuxAction = readText('.github/actions/build-rust-linux/action.yml');
  const cargoConfig = readText('rust/.cargo/config.toml');
  const dockerfile = readText('api/Dockerfile');
  const signingWorkflow = readText('.github/workflows/native-host-signing.yml');

  assert.match(cargoConfig, /target\.x86_64-pc-windows-msvc/u);
  assert.match(cargoConfig, /target-feature=\+crt-static/u);
  assert.match(windowsAction, /\(cd rust && cargo xwin build/u);
  assert.match(windowsAction, /\(cd rust && cargo build/u);
  assert.match(windowsAction, /OpenPath-NativeHost\.prebuilt\.json/u);
  assert.match(windowsAction, /openpathd\.prebuilt\.json/u);
  for (const source of [windowsAction, dockerfile]) {
    assert.match(source, /-p openpath-native-host -p openpathd\b/u);
    assert.match(source, /openpathd-source-hash\.mjs/u);
  }
  // With two files in the artifact its root is windows/, so that is the download target.
  const download = readAction('.github/actions/build-rust-windows/action.yml').runs.steps.find(
    (step) => step.uses?.startsWith('actions/download-artifact@')
  );
  assert.equal(download.with.path, 'windows');
  assert.match(
    dockerfile,
    /COPY --from=rust-builder \/src\/windows\/agent\/prebuilt \.\/windows\/agent\/prebuilt/u
  );
  assert.match(
    dockerfile,
    /COPY windows\/offline-installer\/scripts\/openpathd-source-hash\.mjs /u
  );
  for (const ignoreFile of ['.gitignore', '.dockerignore']) {
    assert.match(readText(ignoreFile), /^windows\/agent\/prebuilt\/?$/mu, ignoreFile);
  }
  assert.match(readText('.gitignore'), /^windows\/agent\/signed\/$/mu);
  assert.match(linuxAction, /\(cd rust && cargo build/u);
  assert.match(dockerfile, /FROM (?:--platform=\S+ )?rust:[^\s]+ AS rust-builder/u);
  assert.match(dockerfile, /cargo xwin build/u);
  assert.match(dockerfile, /--mount=type=cache,target=\/src\/rust\/target/u);
  assert.match(
    dockerfile,
    /COPY --from=rust-builder \/src\/windows\/native-host\/prebuilt \.\/windows\/native-host\/prebuilt/u
  );
  assert.match(signingWorkflow, /Push-Location \(Join-Path \$repoRoot 'rust'\)/u);
  assert.match(
    signingWorkflow,
    /cargo build --manifest-path Cargo\.toml --locked --release --target x86_64-pc-windows-msvc/u
  );
});
