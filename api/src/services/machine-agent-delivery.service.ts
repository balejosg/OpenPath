import { createHash } from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

import * as classroomStorage from '../lib/classroom-storage.js';
import { config } from '../config.js';
import { logger } from '../lib/logger.js';
import {
  buildLinuxAgentPackageManifest,
  buildLinuxAgentPackageManifestFromApt,
  downloadLinuxAgentPackageFromApt,
  buildStoredZip,
  buildWindowsBootstrapBundle,
  buildWindowsAgentFileManifest,
  readServerVersion,
  resolveLinuxAgentPackagePath,
  resolveWindowsAgentManifestFile,
} from '../lib/server-assets.js';

import {
  AGENT_RELEASE_BUNDLE_PATH,
  buildAgentReleaseBundleUrl,
} from '../lib/agent-release-signature.js';
import {
  computeAgentBuild,
  getAgentReleaseBundle,
  getAgentReleaseFile,
  hasAgentCapability,
  resolveAgentReleaseForMachine,
  type AgentReleaseBundleDescriptor,
  type AgentReleaseRepository,
} from './agent-release.service.js';

export type MachineAgentDeliveryError =
  | { code: 'BAD_REQUEST'; message: string }
  | { code: 'CONFLICT'; message: string }
  | { code: 'NOT_FOUND'; message: string }
  | { code: 'UNAVAILABLE'; message: string };

export type MachineAgentDeliveryResult<T> =
  | { ok: true; data: T }
  | { ok: false; error: MachineAgentDeliveryError };

interface ManifestFileDescriptor {
  path: string;
  sha256: string;
  size: number;
}

interface ManifestBundleDescriptor {
  fileCount: number;
  path: string;
  sha256: string;
  size: number;
}

export interface WindowsBootstrapManifestOutput {
  bundle: ManifestBundleDescriptor;
  classroomId: string;
  files: ManifestFileDescriptor[];
  generatedAt: string;
  version: string;
}

export interface WindowsAgentManifestOutput {
  /**
   * Fingerprint of the published file set. Agents update when it changes even
   * if `version` did not, so shipping new code needs no manual version bump.
   */
  build: string;
  files: ManifestFileDescriptor[];
  generatedAt: string;
  version: string;
  /** Present only for a signed canary release. */
  ring?: 'canary';
  sourceSha?: string;
  signature?: string;
  /** Present when the client advertises agent-bundle-v1 and a bundle exists. */
  bundle?: AgentReleaseBundleDescriptor;
}

export interface StableWindowsAgentReleaseOutput {
  build: string;
  version: string;
  fileCount: number;
}

export interface WindowsAgentBundleOutput {
  body: Buffer;
  sha256: string;
  size: number;
  fileCount: number;
}

export interface LinuxAgentManifestOutput {
  bridgeVersions: string[];
  downloadPath: string;
  generatedAt: string;
  minDirectUpgradeVersion: string;
  minSupportedVersion: string;
  packageFileName: string;
  sha256: string;
  size: number;
  version: string;
}

export interface TextFileOutput {
  body: Buffer;
}

export interface BinaryFileOutput {
  body: Buffer;
}

export interface LinuxAgentPackageOutput {
  body: Buffer;
  fileName: string;
}

function toManifestFiles(
  files: ReturnType<typeof buildWindowsAgentFileManifest>
): ManifestFileDescriptor[] {
  return files.map((file) => ({
    path: file.relativePath,
    sha256: file.sha256,
    size: file.size,
  }));
}

/** sha256 over the sorted `path<TAB>sha256` lines of the manifest files. */
export function computeWindowsAgentBuild(files: readonly ManifestFileDescriptor[]): string {
  return computeAgentBuild(files);
}

// Manifest and file requests run in the same process for one deployment. Cache
// the stable fingerprint for a short window so a full agent update does not read
// and hash the whole file set once per file request.
const STABLE_BUILD_CACHE_MS = 30_000;
let stableBuildCache: { value: string; expiresAt: number } | null = null;

// A stable bundle is derived from the local package, so it is cached with the
// same short window as the build fingerprint. The cache key includes the build
// to avoid serving bytes that no longer match the manifest.
let stableBundleCache: {
  build: string;
  bundle: WindowsAgentBundleOutput;
  expiresAt: number;
} | null = null;

function getStableWindowsAgentBuild(): string {
  const now = Date.now();
  if (stableBuildCache && now < stableBuildCache.expiresAt) {
    return stableBuildCache.value;
  }
  const files = buildWindowsAgentFileManifest();
  const value = computeWindowsAgentBuild(toManifestFiles(files));
  stableBuildCache = { value, expiresAt: now + STABLE_BUILD_CACHE_MS };
  return value;
}

function getStableWindowsAgentBundle(
  files: ReturnType<typeof buildWindowsAgentFileManifest> = buildWindowsAgentFileManifest()
): WindowsAgentBundleOutput & { build: string } {
  const now = Date.now();
  const manifestFiles = toManifestFiles(files);
  const build = computeWindowsAgentBuild(manifestFiles);
  if (stableBundleCache && now < stableBundleCache.expiresAt && stableBundleCache.build === build) {
    return { ...stableBundleCache.bundle, build };
  }

  const body = buildStoredZip(
    files.map((file) => ({
      relativePath: file.relativePath,
      body: fs.readFileSync(file.absolutePath),
    }))
  );
  const bundle: WindowsAgentBundleOutput = {
    body,
    sha256: createHash('sha256').update(body).digest('hex'),
    size: body.length,
    fileCount: files.length,
  };
  stableBundleCache = { build, bundle, expiresAt: now + STABLE_BUILD_CACHE_MS };
  return { ...bundle, build };
}

function getStableBundleDescriptor(
  build: string,
  bundle: WindowsAgentBundleOutput
): AgentReleaseBundleDescriptor {
  return {
    path: AGENT_RELEASE_BUNDLE_PATH,
    url: buildAgentReleaseBundleUrl(build),
    sha256: bundle.sha256,
    size: bundle.size,
    fileCount: bundle.fileCount,
  };
}

async function touchMachine(hostname: string): Promise<void> {
  try {
    await classroomStorage.touchMachineLastSeenByHostname(hostname);
  } catch (error) {
    logger.warn('Failed to record machine last_seen for agent delivery', {
      hostname,
      error: error instanceof Error ? error.message : String(error),
    });
  }
}

export function getWindowsBootstrapManifest(
  classroomId: string
): MachineAgentDeliveryResult<WindowsBootstrapManifestOutput> {
  const files = buildWindowsAgentFileManifest({ includeBootstrapFiles: true });
  if (files.length === 0) {
    return {
      ok: false,
      error: { code: 'UNAVAILABLE', message: 'Windows bootstrap package unavailable' },
    };
  }
  const bundle = buildWindowsBootstrapBundle();

  return {
    ok: true,
    data: {
      bundle: {
        path: '/api/agent/windows/bootstrap/bundle.zip',
        fileCount: bundle.fileCount,
        sha256: bundle.sha256,
        size: bundle.size,
      },
      classroomId,
      version: readServerVersion(),
      generatedAt: new Date().toISOString(),
      files: toManifestFiles(files),
    },
  };
}

export function getWindowsBootstrapBundle(): MachineAgentDeliveryResult<BinaryFileOutput> {
  const bundle = buildWindowsBootstrapBundle();
  if (bundle.fileCount === 0) {
    return {
      ok: false,
      error: { code: 'UNAVAILABLE', message: 'Windows bootstrap package unavailable' },
    };
  }

  return {
    ok: true,
    data: {
      body: bundle.body,
    },
  };
}

export function getWindowsBootstrapFile(
  requestedPath: string
): MachineAgentDeliveryResult<TextFileOutput> {
  if (!requestedPath) {
    return {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'file path required' },
    };
  }

  const file = resolveWindowsAgentManifestFile(requestedPath, {
    includeBootstrapFiles: true,
  });
  if (!file) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'File not found in bootstrap package' },
    };
  }

  return {
    ok: true,
    data: {
      body: fs.readFileSync(file.absolutePath),
    },
  };
}

export async function getWindowsAgentManifest(
  machineHostname: string,
  options: {
    capabilityHeader?: string | undefined;
    repository?: AgentReleaseRepository | undefined;
    onMachineSeen?: ((hostname: string) => Promise<void>) | undefined;
  } = {}
): Promise<MachineAgentDeliveryResult<WindowsAgentManifestOutput>> {
  const files = buildWindowsAgentFileManifest();
  if (files.length === 0) {
    return {
      ok: false,
      error: { code: 'UNAVAILABLE', message: 'Windows agent package unavailable' },
    };
  }

  await (options.onMachineSeen ?? touchMachine)(machineHostname);

  const assignment = await resolveAgentReleaseForMachine({
    hostname: machineHostname,
    capabilityHeader: options.capabilityHeader,
    repository: options.repository,
  });
  const wantsBundle = hasAgentCapability(options.capabilityHeader, 'agent-bundle-v1');
  if (assignment.ring === 'canary') {
    const release = assignment.release;
    const bundle = release.bundle;
    const bundleSignature = release.bundleSignature;
    const serveBundle =
      wantsBundle &&
      bundle !== undefined &&
      typeof bundleSignature === 'string' &&
      bundleSignature.length > 0;
    const servedBundle = serveBundle ? bundle : undefined;
    return {
      ok: true,
      data: {
        version: readServerVersion(),
        build: release.build,
        generatedAt: new Date().toISOString(),
        files: release.files,
        ring: 'canary',
        sourceSha: release.sourceSha,
        signature: serveBundle ? bundleSignature : release.signature,
        ...(servedBundle !== undefined ? { bundle: servedBundle } : {}),
      },
    };
  }

  const manifestFiles = toManifestFiles(files);
  const stableBuild = computeWindowsAgentBuild(manifestFiles);
  stableBuildCache = { value: stableBuild, expiresAt: Date.now() + STABLE_BUILD_CACHE_MS };
  let stableBundle: (WindowsAgentBundleOutput & { build: string }) | null = null;
  if (wantsBundle) {
    try {
      stableBundle = getStableWindowsAgentBundle(files);
    } catch (error) {
      // A bundle build failure must not turn a valid stable manifest into a
      // failed update; the agent can still follow the per-file manifest.
      logger.warn('Failed to build the stable Windows agent bundle', {
        error: error instanceof Error ? error.message : String(error),
      });
    }
  }
  return {
    ok: true,
    data: {
      version: readServerVersion(),
      build: stableBuild,
      generatedAt: new Date().toISOString(),
      files: manifestFiles,
      ...(stableBundle ? { bundle: getStableBundleDescriptor(stableBuild, stableBundle) } : {}),
    },
  };
}

/**
 * The build stable machines are served now: the same fingerprint the stable
 * manifest carries, read without a machine token so an operator holding the
 * release token can check a stable fleet against it.
 */
export function getStableWindowsAgentRelease(): MachineAgentDeliveryResult<StableWindowsAgentReleaseOutput> {
  const files = buildWindowsAgentFileManifest();
  if (files.length === 0) {
    return {
      ok: false,
      error: { code: 'UNAVAILABLE', message: 'Windows agent package unavailable' },
    };
  }

  const build = computeWindowsAgentBuild(toManifestFiles(files));
  stableBuildCache = { value: build, expiresAt: Date.now() + STABLE_BUILD_CACHE_MS };
  return {
    ok: true,
    data: { build, version: readServerVersion(), fileCount: files.length },
  };
}

export async function getWindowsAgentFile(
  machineHostname: string,
  requestedPath: string,
  options: {
    build?: string | undefined;
    capabilityHeader?: string | undefined;
    repository?: AgentReleaseRepository | undefined;
    onMachineSeen?: ((hostname: string) => Promise<void>) | undefined;
  } = {}
): Promise<MachineAgentDeliveryResult<TextFileOutput>> {
  if (!requestedPath) {
    return {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'file path required' },
    };
  }

  const repository = options.repository;
  const assignment = await resolveAgentReleaseForMachine({
    hostname: machineHostname,
    capabilityHeader: options.capabilityHeader,
    repository,
  });
  const pinnedBuild = options.build?.trim().toLowerCase() ?? '';

  if (pinnedBuild) {
    if (assignment.ring === 'canary') {
      if (pinnedBuild !== assignment.release.build) {
        return {
          ok: false,
          error: {
            code: 'CONFLICT',
            message: `Release ${pinnedBuild} is not the build assigned to this machine`,
          },
        };
      }
    } else {
      const stableBuild = getStableWindowsAgentBuild();
      if (pinnedBuild !== stableBuild) {
        return {
          ok: false,
          error: {
            code: 'CONFLICT',
            message: `Release ${pinnedBuild} is not the build assigned to this machine`,
          },
        };
      }
    }
  }

  await (options.onMachineSeen ?? touchMachine)(machineHostname);

  if (assignment.ring === 'canary') {
    const releaseFile = await getAgentReleaseFile(
      assignment.release.build,
      requestedPath.trim().replaceAll('\\', '/'),
      repository
    );
    if (!releaseFile.ok) {
      return {
        ok: false,
        error: { code: 'NOT_FOUND', message: 'File not found in the assigned release' },
      };
    }
    return {
      ok: true,
      data: {
        body: releaseFile.data.content,
      },
    };
  }

  const file = resolveWindowsAgentManifestFile(requestedPath);
  if (!file) {
    return {
      ok: false,
      error: { code: 'NOT_FOUND', message: 'File not found in agent package' },
    };
  }

  return {
    ok: true,
    data: {
      body: fs.readFileSync(file.absolutePath),
    },
  };
}

export async function getWindowsAgentBundle(
  machineHostname: string,
  options: {
    build?: string | undefined;
    capabilityHeader?: string | undefined;
    repository?: AgentReleaseRepository | undefined;
    onMachineSeen?: ((hostname: string) => Promise<void>) | undefined;
  } = {}
): Promise<MachineAgentDeliveryResult<WindowsAgentBundleOutput>> {
  const repository = options.repository;
  const assignment = await resolveAgentReleaseForMachine({
    hostname: machineHostname,
    capabilityHeader: options.capabilityHeader,
    repository,
  });
  const pinnedBuild = options.build?.trim().toLowerCase() ?? '';

  if (pinnedBuild) {
    if (assignment.ring === 'canary') {
      if (pinnedBuild !== assignment.release.build) {
        return {
          ok: false,
          error: {
            code: 'CONFLICT',
            message: `Release ${pinnedBuild} is not the build assigned to this machine`,
          },
        };
      }
    } else {
      const stableBuild = getStableWindowsAgentBuild();
      if (pinnedBuild !== stableBuild) {
        return {
          ok: false,
          error: {
            code: 'CONFLICT',
            message: `Release ${pinnedBuild} is not the build assigned to this machine`,
          },
        };
      }
    }
  }

  await (options.onMachineSeen ?? touchMachine)(machineHostname);

  if (assignment.ring === 'canary') {
    const releaseBundle = await getAgentReleaseBundle(assignment.release.build, repository);
    if (!releaseBundle.ok) {
      return {
        ok: false,
        error: { code: 'NOT_FOUND', message: 'Bundle not found in the assigned release' },
      };
    }
    return {
      ok: true,
      data: {
        body: releaseBundle.data.content,
        sha256: releaseBundle.data.sha256,
        size: releaseBundle.data.size,
        fileCount: releaseBundle.data.fileCount,
      },
    };
  }

  const bundle = getStableWindowsAgentBundle();
  if (pinnedBuild && bundle.build !== pinnedBuild) {
    return {
      ok: false,
      error: {
        code: 'CONFLICT',
        message: `Release ${pinnedBuild} is not the build assigned to this machine`,
      },
    };
  }
  return {
    ok: true,
    data: {
      body: bundle.body,
      sha256: bundle.sha256,
      size: bundle.size,
      fileCount: bundle.fileCount,
    },
  };
}

export async function getLinuxAgentManifest(
  machineHostname: string
): Promise<MachineAgentDeliveryResult<LinuxAgentManifestOutput>> {
  let packageEntry = buildLinuxAgentPackageManifest();
  if (!packageEntry && config.aptRepoUrl) {
    packageEntry = await buildLinuxAgentPackageManifestFromApt(config.aptRepoUrl);
  }

  if (!packageEntry) {
    return {
      ok: false,
      error: { code: 'UNAVAILABLE', message: 'Linux agent package unavailable' },
    };
  }

  await touchMachine(machineHostname);

  return {
    ok: true,
    data: {
      version: packageEntry.version,
      generatedAt: new Date().toISOString(),
      packageFileName: packageEntry.packageFileName,
      sha256: packageEntry.sha256,
      size: packageEntry.size,
      minSupportedVersion: packageEntry.minSupportedVersion,
      minDirectUpgradeVersion: packageEntry.minDirectUpgradeVersion,
      bridgeVersions: packageEntry.bridgeVersions,
      downloadPath: packageEntry.downloadPath,
    },
  };
}

export async function getLinuxAgentPackage(
  machineHostname: string,
  requestedVersion: string
): Promise<MachineAgentDeliveryResult<LinuxAgentPackageOutput>> {
  if (!requestedVersion) {
    return {
      ok: false,
      error: { code: 'BAD_REQUEST', message: 'version path parameter required' },
    };
  }

  const absolutePath = resolveLinuxAgentPackagePath(requestedVersion);
  await touchMachine(machineHostname);

  if (!absolutePath) {
    if (config.aptRepoUrl) {
      const packageEntry = await downloadLinuxAgentPackageFromApt(
        config.aptRepoUrl,
        requestedVersion
      );
      if (packageEntry) {
        return {
          ok: true,
          data: packageEntry,
        };
      }
    }

    return {
      ok: false,
      error: { code: 'UNAVAILABLE', message: 'Linux agent package unavailable' },
    };
  }

  return {
    ok: true,
    data: {
      body: fs.readFileSync(absolutePath),
      fileName: path.basename(absolutePath),
    },
  };
}

export default {
  getStableWindowsAgentRelease,
  getLinuxAgentManifest,
  getLinuxAgentPackage,
  getWindowsAgentBundle,
  getWindowsAgentFile,
  getWindowsAgentManifest,
  getWindowsBootstrapBundle,
  getWindowsBootstrapFile,
  getWindowsBootstrapManifest,
};
