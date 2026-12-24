#!/usr/bin/env node

import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { appendFileSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, isAbsolute, join, relative, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

import {
  parseDebianStanzas,
  parseSha256Sidecar,
  validateOpenPathPromotionContractV2,
} from './openpath-promotion-contract.mjs';
import {
  computeReleaseInputFingerprint,
  RELEASE_INPUT_DEFINITIONS,
} from './openpath-release-inputs.mjs';
import { findPreviousPromotionContract } from './publish-openpath-promotion-contract.mjs';

const scriptDir = dirname(fileURLToPath(import.meta.url));
const defaultRepoRoot = resolve(scriptDir, '..');
const WINDOWS_TEMPLATE_ASSET = 'OpenPath-Windows-Setup-Template.exe';
const WINDOWS_SIDECAR_ASSET = `${WINDOWS_TEMPLATE_ASSET}.sha256`;
const WINDOWS_PAYLOAD_MANIFEST_ASSET = 'payload-manifest.json';
const WINDOWS_RELEASE_SCRIPTS_CHECK = 'Release Scripts Success';
const WEDU_CHECK = 'WEDU captive portal lab';

function sha256(bytes) {
  return createHash('sha256').update(bytes).digest('hex');
}

function defaultGitExec(args, cwd) {
  return execFileSync('git', args, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
}

function defaultGhExec(args, cwd) {
  return execFileSync('gh', args, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
}

function resolveContainedPath(root, relativePath, label) {
  const resolvedRoot = resolve(root);
  const resolvedPath = resolve(resolvedRoot, relativePath);
  const fromRoot = relative(resolvedRoot, resolvedPath);
  if (isAbsolute(fromRoot) || fromRoot === '..' || fromRoot.startsWith('../')) {
    throw new Error(`${label} must stay inside ${resolvedRoot}`);
  }
  return resolvedPath;
}

/**
 * Verify that the published Windows release assets still match the immutable
 * v2 contract component that the release train published for the ancestor.
 */
export function verifyReusedWindowsAssets({
  contract,
  templateBytes,
  sidecarText,
  payloadManifestBytes,
}) {
  const templateSha256 = sha256(templateBytes);
  if (templateSha256 !== contract.templateSha256) {
    throw new Error(
      `Reused Windows template SHA256 ${templateSha256} does not match contract ${contract.templateSha256}`
    );
  }
  const sidecarSha256 = parseSha256Sidecar(sidecarText, WINDOWS_TEMPLATE_ASSET);
  if (sidecarSha256 !== templateSha256) {
    throw new Error(
      `Reused Windows sidecar SHA256 ${sidecarSha256} does not match template bytes ${templateSha256}`
    );
  }
  const payloadManifestSha256 = sha256(payloadManifestBytes);
  if (payloadManifestSha256 !== contract.payloadManifestSha256) {
    throw new Error(
      `Reused Windows payload manifest SHA256 ${payloadManifestSha256} does not match contract ${contract.payloadManifestSha256}`
    );
  }
  let payloadManifest;
  try {
    payloadManifest = JSON.parse(payloadManifestBytes.toString('utf8'));
  } catch (error) {
    throw new Error(`Reused Windows payload manifest is not valid JSON: ${error.message}`);
  }
  if (payloadManifest?.schemaVersion !== 1 || !Array.isArray(payloadManifest?.payloads)) {
    throw new Error('Reused Windows payload manifest has an unsupported schema');
  }
  return true;
}

/**
 * Verify that the APT package advertised for the ancestor contract is still
 * published in gh-pages with the contracted version, filename and bytes.
 */
export function verifyReusedLinuxDeb({ contract, releaseText, packagesText, debBytes }) {
  const releaseFields = parseDebianStanzas(releaseText).find(
    (fields) => fields.Suite || fields.Codename
  );
  if (!releaseFields || releaseFields.Suite !== contract.aptSuite) {
    throw new Error(`Reused APT Release metadata does not advertise suite ${contract.aptSuite}`);
  }
  if (releaseFields.Codename && releaseFields.Codename !== contract.aptSuite) {
    throw new Error(`Reused APT Release metadata does not advertise codename ${contract.aptSuite}`);
  }
  const matchingStanzas = parseDebianStanzas(packagesText).filter(
    (fields) => fields.Package === 'openpath-dnsmasq' && fields.Filename === contract.filename
  );
  if (matchingStanzas.length !== 1) {
    throw new Error('Reused APT Packages metadata does not contain exactly one matching stanza');
  }
  const stanza = matchingStanzas[0];
  if (stanza.Version !== contract.packageVersion) {
    throw new Error(
      `Reused APT Packages version ${stanza.Version} does not match contract ${contract.packageVersion}`
    );
  }
  if (stanza.SHA256 !== contract.sha256) {
    throw new Error(
      `Reused APT Packages SHA256 ${stanza.SHA256} does not match contract ${contract.sha256}`
    );
  }
  const debSha256 = sha256(debBytes);
  if (debSha256 !== contract.sha256) {
    throw new Error(
      `Reused APT package bytes SHA256 ${debSha256} do not match contract ${contract.sha256}`
    );
  }
  return true;
}

function hasGreenCheckRun({ repository, sha, checkName, ghExec }) {
  const encodedName = encodeURIComponent(checkName);
  const output = ghExec([
    'api',
    `repos/${repository}/commits/${sha}/check-runs?check_name=${encodedName}`,
    '--jq',
    '[.check_runs[] | select(.status == "completed" and .conclusion == "success")] | length',
  ]);
  return Number.parseInt(String(output).trim(), 10) > 0;
}

function resolveReleaseTagTargetSha({ repoRoot, releaseTag, gitExec }) {
  try {
    return String(gitExec(['rev-parse', '--verify', `${releaseTag}^{commit}`], repoRoot)).trim();
  } catch {
    gitExec(['fetch', '--no-tags', 'origin', `refs/tags/${releaseTag}`], repoRoot);
    return String(gitExec(['rev-parse', '--verify', `${releaseTag}^{commit}`], repoRoot)).trim();
  }
}

function defaultFetchReleaseAssets({ repoRoot, releaseTag, ghExec }) {
  const assetsRoot = mkdtempSync(join(tmpdir(), 'openpath-reuse-release-assets-'));
  try {
    ghExec(
      [
        'release',
        'download',
        releaseTag,
        '--pattern',
        WINDOWS_TEMPLATE_ASSET,
        '--pattern',
        WINDOWS_SIDECAR_ASSET,
        '--pattern',
        WINDOWS_PAYLOAD_MANIFEST_ASSET,
        '--dir',
        assetsRoot,
      ],
      repoRoot
    );
    return {
      templateBytes: readFileSync(join(assetsRoot, WINDOWS_TEMPLATE_ASSET)),
      sidecarText: readFileSync(join(assetsRoot, WINDOWS_SIDECAR_ASSET), 'utf8'),
      payloadManifestBytes: readFileSync(join(assetsRoot, WINDOWS_PAYLOAD_MANIFEST_ASSET)),
    };
  } finally {
    rmSync(assetsRoot, { recursive: true, force: true });
  }
}

/**
 * Resolve whether this push may reuse the Windows release artifacts and the
 * APT package already verified for an ancestor commit. Every check fails
 * closed: any missing contract, red check, tag mismatch, hash mismatch or
 * unexpected error turns the reuse output into false so the full train runs.
 */
export function resolveOpenPathReleaseReuse({
  repoRoot = defaultRepoRoot,
  pagesRoot,
  openpathSha,
  forceRebuild = false,
  repository = process.env.GITHUB_REPOSITORY ?? '',
  gitExec = defaultGitExec,
  ghExec = defaultGhExec,
  fetchReleaseAssets = null,
}) {
  const reasons = [];
  const result = {
    reuseWindowsRelease: false,
    reuseLinuxDeb: false,
    reuseSourceSha: '',
    reuseSourceTag: '',
    reuseSourceLinuxSha: '',
    reasons,
  };

  if (forceRebuild) {
    reasons.push('force-rebuild');
    return result;
  }
  if (!pagesRoot) {
    reasons.push('missing-gh-pages-root');
    return result;
  }

  const currentFingerprints = Object.fromEntries(
    Object.keys(RELEASE_INPUT_DEFINITIONS).map((component) => [
      component,
      computeReleaseInputFingerprint({ repoRoot, component }),
    ])
  );

  const previous = findPreviousPromotionContract({
    repoRoot: resolve(repoRoot),
    pagesRoot: resolve(pagesRoot),
    openpathSha,
    gitExec,
  });
  if (!previous) {
    reasons.push('no-previous-contract');
    return result;
  }
  const previousContract = validateOpenPathPromotionContractV2(previous.contract);

  const windowsComponent = previousContract.components.windowsOfflineInstaller;
  const linuxComponent = previousContract.components.linuxAgent;
  const browserComponent = previousContract.components.browserPolicy;

  const windowsUnchanged =
    windowsComponent.inputsSha256 === currentFingerprints.windowsOfflineInstaller &&
    browserComponent.inputsSha256 === currentFingerprints.browserPolicy;
  const linuxUnchanged = linuxComponent.inputsSha256 === currentFingerprints.linuxAgent;

  if (windowsUnchanged) {
    try {
      if (!repository) throw new Error('GITHUB_REPOSITORY is required to verify ancestor checks');
      const tagTargetSha = resolveReleaseTagTargetSha({
        repoRoot: resolve(repoRoot),
        releaseTag: windowsComponent.releaseTag,
        gitExec,
      });
      if (tagTargetSha !== windowsComponent.sourceSha) {
        throw new Error(
          `Release tag ${windowsComponent.releaseTag} resolves to ${tagTargetSha}, expected ${windowsComponent.sourceSha}`
        );
      }
      if (
        !hasGreenCheckRun({
          repository,
          sha: previousContract.openpathSha,
          checkName: WINDOWS_RELEASE_SCRIPTS_CHECK,
          ghExec,
        })
      ) {
        throw new Error(
          `Ancestor ${previousContract.openpathSha} has no green ${WINDOWS_RELEASE_SCRIPTS_CHECK} check`
        );
      }
      if (
        !hasGreenCheckRun({
          repository,
          sha: windowsComponent.sourceSha,
          checkName: WEDU_CHECK,
          ghExec,
        })
      ) {
        throw new Error(
          `Windows source ${windowsComponent.sourceSha} has no green ${WEDU_CHECK} check`
        );
      }
      const fetchAssets =
        fetchReleaseAssets ?? ((options) => defaultFetchReleaseAssets({ ...options, ghExec }));
      const assets = fetchAssets({
        repoRoot: resolve(repoRoot),
        releaseTag: windowsComponent.releaseTag,
        ghExec,
      });
      verifyReusedWindowsAssets({ contract: windowsComponent, ...assets });
      result.reuseWindowsRelease = true;
      result.reuseSourceSha = windowsComponent.sourceSha;
      result.reuseSourceTag = windowsComponent.releaseTag;
      reasons.push('windows-fingerprints-unchanged-and-verified');
    } catch (error) {
      reasons.push(`windows-reuse-rejected: ${error.message}`);
    }
  } else {
    reasons.push('windows-fingerprints-changed');
  }

  if (linuxUnchanged) {
    try {
      const aptRoot = join(resolve(pagesRoot), 'apt');
      const packagesText = readFileSync(
        join(aptRoot, 'dists', linuxComponent.aptSuite, 'main', 'binary-amd64', 'Packages'),
        'utf8'
      );
      const releaseText = readFileSync(
        join(aptRoot, 'dists', linuxComponent.aptSuite, 'Release'),
        'utf8'
      );
      const debPath = resolveContainedPath(aptRoot, linuxComponent.filename, 'APT filename');
      verifyReusedLinuxDeb({
        contract: linuxComponent,
        releaseText,
        packagesText,
        debBytes: readFileSync(debPath),
      });
      result.reuseLinuxDeb = true;
      result.reuseSourceLinuxSha = linuxComponent.sourceSha;
      reasons.push('linux-deb-published-and-verified');
    } catch (error) {
      reasons.push(`linux-deb-reuse-rejected: ${error.message}`);
    }
  } else {
    reasons.push('linux-fingerprints-changed');
  }

  return result;
}

function parseCliArgs(argv) {
  const parsed = {};
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    if (!arg.startsWith('--')) throw new Error(`Unknown argument: ${arg}`);
    const key = arg.slice(2);
    const value = argv[index + 1];
    if (value === undefined || value.startsWith('--')) {
      throw new Error(`Value is required for --${key}`);
    }
    parsed[key] = value;
    index += 1;
  }
  return parsed;
}

function requireArgument(args, name) {
  const value = String(args[name] ?? '').trim();
  if (!value) throw new Error(`--${name} is required`);
  return value;
}

function appendSummary(summaryPath, result) {
  const summary = String(summaryPath ?? '').trim();
  if (!summary) return;
  const lines = [
    '## Release reuse decision',
    '',
    `- reuse_windows_release: \`${result.reuseWindowsRelease}\``,
    `- reuse_linux_deb: \`${result.reuseLinuxDeb}\``,
    `- reuse_source_sha: \`${result.reuseSourceSha || 'none'}\``,
    `- reuse_source_tag: \`${result.reuseSourceTag || 'none'}\``,
    `- reasons: ${result.reasons.join('; ')}`,
    '',
  ];
  appendFileSync(summary, `${lines.join('\n')}\n`, 'utf8');
}

function runCli() {
  const [command, ...rawArgs] = process.argv.slice(2);
  if (command === undefined || command === '') return;
  if (command !== 'resolve') {
    throw new Error(`Unknown argument: ${command}`);
  }
  const args = parseCliArgs(rawArgs);
  let result;
  try {
    result = resolveOpenPathReleaseReuse({
      repoRoot: args['repo-root'] ?? defaultRepoRoot,
      pagesRoot: requireArgument(args, 'pages-root'),
      openpathSha: requireArgument(args, 'openpath-sha'),
      forceRebuild: String(args['force-rebuild'] ?? 'false').trim() === 'true',
      ...(args.repository ? { repository: args.repository } : {}),
    });
  } catch (error) {
    // Fail closed: an unexpected resolver error must run the full train, not
    // fail the workflow or skip the Windows qualification jobs.
    console.log(
      `::warning::Release reuse resolver failed; rebuilding everything: ${error.message}`
    );
    result = {
      reuseWindowsRelease: false,
      reuseLinuxDeb: false,
      reuseSourceSha: '',
      reuseSourceTag: '',
      reuseSourceLinuxSha: '',
      reasons: [`resolver-error: ${error.message}`],
    };
  }

  const outputPath = String(args.output ?? '').trim();
  const lines = [
    `reuse_windows_release=${result.reuseWindowsRelease ? 'true' : 'false'}`,
    `reuse_linux_deb=${result.reuseLinuxDeb ? 'true' : 'false'}`,
    `reuse_source_sha=${result.reuseSourceSha}`,
    `reuse_source_tag=${result.reuseSourceTag}`,
    `reuse_source_linux_sha=${result.reuseSourceLinuxSha}`,
  ];
  const outputText = `${lines.join('\n')}\n`;
  if (outputPath) {
    appendFileSync(outputPath, outputText, 'utf8');
  } else {
    process.stdout.write(outputText);
  }
  appendSummary(args.summary, result);
  console.log(
    `Release reuse: windows=${result.reuseWindowsRelease} linuxDeb=${result.reuseLinuxDeb} source=${result.reuseSourceSha || 'none'} reasons=${result.reasons.join('; ')}`
  );
}

const invokedPath = process.argv[1] !== undefined ? pathToFileURL(process.argv[1]).href : '';
if (invokedPath === import.meta.url) {
  runCli();
}
