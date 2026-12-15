import { createHash, randomUUID } from 'node:crypto';
import { chmod, mkdir, readFile, rename, rm, stat, writeFile } from 'node:fs/promises';
import path from 'node:path';

import {
  WINDOWS_OFFLINE_INSTALLER_REUSABLE_CONFIG_SCHEMA,
  WINDOWS_OFFLINE_INSTALLER_REUSABLE_SCHEMA_VERSION,
  type WindowsOfflineInstallerReusableConfig,
} from '@openpath/shared/windows-offline-installer';

import { isAdminToken } from '../lib/auth.js';
import { getJwtSecret } from '../lib/auth-config.js';
import {
  applyOverlay,
  computeReusableInstallerCacheKey,
  createReusableWindowsOfflineDownloadReference,
  hashFileSha256,
  reusableInstallerStorageFileName,
} from '../lib/windows-offline-installer.js';
import { validateArtifactStorageFileName } from './windows-offline-installer-download-refs.service.js';
import {
  loadWindowsOfflineInstallerConfig,
  type WindowsOfflineInstallerConfig,
} from '../lib/windows-offline-installer-config.js';
import {
  loadCachedWindowsOfflineTemplate,
  WindowsOfflineTemplateCacheError,
  type CachedWindowsOfflineTemplate,
} from '../lib/windows-offline-installer-template.js';
import { logger } from '../lib/logger.js';
import type { JWTPayload } from '../types/index.js';

export class WindowsOfflineInstallerError extends Error {
  readonly code: string;

  constructor(code: string, message: string) {
    super(message);
    this.code = code;
    this.name = 'WindowsOfflineInstallerError';
  }
}

export interface GenerateWindowsOfflineInstallerInput {
  apiUrl: string;
  classroomId?: string;
  user: JWTPayload;
}

export interface WindowsOfflineInstallerArtifact {
  fileName: string;
  version: string;
  sha256: string;
  downloadUrl: string;
  downloadExpiresAt: string;
  reusable: true;
  artifactPath: string;
  reference: string;
  referenceHash: string;
  expiresAt: Date;
}

export interface ArtifactServiceDeps {
  applyOverlay?: typeof applyOverlay;
  env?: Readonly<Record<string, string | undefined>>;
  loadTemplate?: (config: WindowsOfflineInstallerConfig) => CachedWindowsOfflineTemplate;
  now?: () => Date;
  renameArtifact?: (sourcePath: string, targetPath: string) => Promise<void>;
  signingSecret?: string;
}

interface ReusableArtifactCacheMetadata {
  schemaVersion: 1;
  cacheKeyHash: string;
  templateVersion: string;
  templateCommit: string;
  apiUrl: string;
  fileName: string;
  version: string;
  sha256: string;
  size: number;
}

const REUSABLE_INSTALLER_FILE_NAME = 'OpenPath-Windows-Setup.exe';

export function sanitizeWindowsInstallerFileName(classroomName: string): string {
  const sanitized = classroomName
    .normalize('NFKD')
    // eslint-disable-next-line no-control-regex
    .replace(/[\u0000-\u001F]/g, '')
    .replace(/[^A-Za-z0-9 _.-]+/g, '')
    .replace(/\s+/g, ' ')
    .trim()
    .replace(/^[.\s]+|[.\s]+$/g, '')
    .slice(0, 80);

  const safeName = sanitized.length > 0 ? sanitized : 'classroom';
  return `OpenPath-${safeName.replace(/\s+/g, '-')}-Windows-Setup.exe`;
}

function buildDownloadUrl(baseUrl: string, rawReference: string): string {
  const url = new URL(baseUrl);
  url.pathname = `${url.pathname.replace(/\/+$/u, '')}/api/windows-offline-installer/download`;
  url.search = new URLSearchParams({ ref: rawReference }).toString();
  url.hash = '';
  return url.toString();
}

function reusableCacheMetadataPath(artifactsDir: string, storageFileName: string): string {
  return path.join(artifactsDir, `.${storageFileName}.json`);
}

function parseReusableCacheMetadata(raw: string): ReusableArtifactCacheMetadata | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw);
  } catch {
    return null;
  }

  if (typeof parsed !== 'object' || parsed === null) return null;
  const record = parsed as Record<string, unknown>;
  if (record.schemaVersion !== 1) return null;
  const requiredStrings = [
    'cacheKeyHash',
    'templateVersion',
    'templateCommit',
    'apiUrl',
    'fileName',
    'version',
    'sha256',
  ];
  for (const key of requiredStrings) {
    if (typeof record[key] !== 'string' || record[key].length === 0) return null;
  }
  if (
    typeof record.size !== 'number' ||
    !Number.isInteger(record.size) ||
    record.size <= 0 ||
    !/^[0-9a-f]{64}$/u.test(String(record.sha256))
  ) {
    return null;
  }
  if (record.fileName !== REUSABLE_INSTALLER_FILE_NAME) return null;

  return parsed as ReusableArtifactCacheMetadata;
}

export interface WindowsOfflineInstallerService {
  generate(input: GenerateWindowsOfflineInstallerInput): Promise<WindowsOfflineInstallerArtifact>;
  resolvePublishedArtifactPath(referenceHash: string): string;
}

export function createWindowsOfflineInstallerService(
  deps: ArtifactServiceDeps = {}
): WindowsOfflineInstallerService {
  const applyInstallerOverlay = deps.applyOverlay ?? applyOverlay;
  const now = deps.now ?? ((): Date => new Date());
  const renameArtifact = deps.renameArtifact ?? rename;

  function loadConfig(apiUrl: string): WindowsOfflineInstallerConfig {
    try {
      return loadWindowsOfflineInstallerConfig(deps.env, { openpathUrl: apiUrl });
    } catch {
      throw new WindowsOfflineInstallerError(
        'CONFIG_INVALID',
        'Offline installer configuration invalid'
      );
    }
  }

  function loadTemplate(config: WindowsOfflineInstallerConfig): CachedWindowsOfflineTemplate {
    try {
      if (deps.loadTemplate) return deps.loadTemplate(config);
      return loadCachedWindowsOfflineTemplate(config.templateDir, {
        version: config.templateVersion,
        commit: config.templateCommit,
        sha256: config.templateSha256,
        releaseTag: config.templateReleaseTag,
      });
    } catch (error) {
      logger.error('offline_installer_template_unavailable', {
        code: error instanceof WindowsOfflineTemplateCacheError ? error.code : 'TEMPLATE_ERROR',
        version: config.templateVersion,
      });
      throw new WindowsOfflineInstallerError('TEMPLATE_UNAVAILABLE', 'Template cache unavailable');
    }
  }

  function buildReusablePayload(apiUrl: string): WindowsOfflineInstallerReusableConfig {
    try {
      return WINDOWS_OFFLINE_INSTALLER_REUSABLE_CONFIG_SCHEMA.parse({
        schemaVersion: WINDOWS_OFFLINE_INSTALLER_REUSABLE_SCHEMA_VERSION,
        apiUrl,
        options: {
          approvedStudentBrowsers: ['Firefox'],
          installFirefoxIfMissing: true,
          enforceManagedBrowserBoundary: true,
          // Web-generated installers always use the product-default
          // compatibility profile: installed and Microsoft-signed applications
          // keep working while portable/user-writable execution and unapproved
          // browsers stay blocked. Strict mode remains an explicit opt-in.
          appControlProfile: 'ManagedBrowserCompatibility',
        },
      });
    } catch {
      throw new WindowsOfflineInstallerError('PAYLOAD_INVALID', 'Installer payload invalid');
    }
  }

  function resolveSigningSecret(): string {
    return deps.signingSecret ?? process.env.JWT_SECRET?.trim() ?? getJwtSecret();
  }

  async function readVerifiedCache(params: {
    artifactsDir: string;
    storageFileName: string;
    cacheKeyHash: string;
    templateVersion: string;
    templateCommit: string;
    apiUrl: string;
  }): Promise<{ sha256: string } | null> {
    try {
      const raw = await readFile(
        reusableCacheMetadataPath(params.artifactsDir, params.storageFileName),
        'utf8'
      );
      const metadata = parseReusableCacheMetadata(raw);
      if (!metadata) return null;
      if (
        metadata.cacheKeyHash !== params.cacheKeyHash ||
        metadata.templateVersion !== params.templateVersion ||
        metadata.templateCommit !== params.templateCommit ||
        metadata.apiUrl !== params.apiUrl
      ) {
        return null;
      }

      const artifactPath = path.join(params.artifactsDir, params.storageFileName);
      const fileStat = await stat(artifactPath);
      if (!fileStat.isFile() || fileStat.size !== metadata.size) return null;
      const actualSha256 = await hashFileSha256(artifactPath);
      if (actualSha256 !== metadata.sha256) return null;
      return { sha256: metadata.sha256 };
    } catch {
      return null;
    }
  }

  async function ensureReusableArtifact(params: {
    config: WindowsOfflineInstallerConfig;
    template: CachedWindowsOfflineTemplate;
    payload: WindowsOfflineInstallerReusableConfig;
    storageFileName: string;
    cacheKeyHash: string;
  }): Promise<{ artifactPath: string; sha256: string }> {
    const { config, template, payload, storageFileName, cacheKeyHash } = params;
    const artifactPath = path.join(config.artifactsDir, storageFileName);
    const cached = await readVerifiedCache({
      artifactsDir: config.artifactsDir,
      storageFileName,
      cacheKeyHash,
      templateVersion: config.templateVersion,
      templateCommit: config.templateCommit,
      apiUrl: payload.apiUrl,
    });
    if (cached) {
      return { artifactPath, sha256: cached.sha256 };
    }

    const stagingPath = path.join(
      config.artifactsDir,
      `.${String(process.pid)}-${randomUUID()}.staging.exe`
    );
    const metadataPath = reusableCacheMetadataPath(config.artifactsDir, storageFileName);
    const stagingMetadataPath = `${metadataPath}.${String(process.pid)}.${randomUUID()}.tmp`;

    try {
      try {
        await applyInstallerOverlay(template.filePath, stagingPath, payload);
      } catch {
        throw new WindowsOfflineInstallerError('OVERLAY_FAILED', 'Template customization failed');
      }

      const artifactSha256 = await hashFileSha256(stagingPath);
      const artifactSize = (await stat(stagingPath)).size;
      const metadata: ReusableArtifactCacheMetadata = {
        schemaVersion: 1,
        cacheKeyHash,
        templateVersion: config.templateVersion,
        templateCommit: config.templateCommit,
        apiUrl: payload.apiUrl,
        fileName: REUSABLE_INSTALLER_FILE_NAME,
        version: template.version,
        sha256: artifactSha256,
        size: artifactSize,
      };

      try {
        await renameArtifact(stagingPath, artifactPath);
      } catch {
        await rm(artifactPath, { force: true });
        throw new WindowsOfflineInstallerError(
          'ARTIFACT_PUBLISH_FAILED',
          'Installer artifact could not be published'
        );
      }

      try {
        await writeFile(stagingMetadataPath, `${JSON.stringify(metadata)}\n`, { mode: 0o600 });
        await rename(stagingMetadataPath, metadataPath);
      } catch {
        await rm(stagingMetadataPath, { force: true });
        throw new WindowsOfflineInstallerError(
          'ARTIFACT_PUBLISH_FAILED',
          'Installer cache metadata could not be published'
        );
      }

      return { artifactPath, sha256: artifactSha256 };
    } finally {
      await rm(stagingPath, { force: true });
      await rm(stagingMetadataPath, { force: true });
    }
  }

  async function generate(
    input: GenerateWindowsOfflineInstallerInput
  ): Promise<WindowsOfflineInstallerArtifact> {
    if (!isAdminToken(input.user)) {
      throw new WindowsOfflineInstallerError('FORBIDDEN', 'Admin access required');
    }

    const config = loadConfig(input.apiUrl);
    const template = loadTemplate(config);
    const payload = buildReusablePayload(input.apiUrl);
    const cacheKeyHash = computeReusableInstallerCacheKey({
      templateVersion: config.templateVersion,
      templateCommit: config.templateCommit,
      apiUrl: input.apiUrl,
    });
    const storageFileName = reusableInstallerStorageFileName(cacheKeyHash);

    try {
      await mkdir(config.artifactsDir, { recursive: true, mode: 0o700 });
      await chmod(config.artifactsDir, 0o700);
    } catch {
      throw new WindowsOfflineInstallerError(
        'ARTIFACTS_UNAVAILABLE',
        'Offline installer artifact storage unavailable'
      );
    }

    let artifact: { artifactPath: string; sha256: string };
    try {
      artifact = await ensureReusableArtifact({
        config,
        template,
        payload,
        storageFileName,
        cacheKeyHash,
      });
    } catch (error) {
      if (error instanceof WindowsOfflineInstallerError) throw error;
      logger.error('offline_installer_generation_failed', { code: 'GENERATION_FAILED' });
      throw new WindowsOfflineInstallerError('GENERATION_FAILED', 'Installer generation failed');
    }

    const expiresAt = new Date(now().getTime() + config.downloadRefTtlMinutes * 60_000);
    let rawReference: string;
    try {
      rawReference = createReusableWindowsOfflineDownloadReference({
        cacheKeyHash,
        expiresAt,
        secret: resolveSigningSecret(),
      });
    } catch {
      throw new WindowsOfflineInstallerError(
        'REFERENCE_MINT_FAILED',
        'Could not create download reference'
      );
    }

    return {
      fileName: REUSABLE_INSTALLER_FILE_NAME,
      version: template.version,
      sha256: artifact.sha256,
      downloadUrl: buildDownloadUrl(input.apiUrl, rawReference),
      downloadExpiresAt: expiresAt.toISOString(),
      reusable: true,
      artifactPath: artifact.artifactPath,
      reference: rawReference,
      referenceHash: createHash('sha256').update(rawReference).digest('hex'),
      expiresAt,
    };
  }

  function resolvePublishedArtifactPath(referenceHash: string): string {
    const config = loadConfig('https://openpath.invalid');
    let storageFileName = referenceHash;
    if (/^[0-9a-f]{64}$/u.test(referenceHash)) {
      storageFileName = `${referenceHash.slice(0, 32)}.exe`;
    }
    return path.join(config.artifactsDir, validateArtifactStorageFileName(storageFileName));
  }

  return { generate, resolvePublishedArtifactPath };
}
