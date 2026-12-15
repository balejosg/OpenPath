import { createReadStream } from 'node:fs';
import { access, readFile, rm, stat } from 'node:fs/promises';
import path from 'node:path';

import type express from 'express';
import type { RequestHandler } from 'express';

import {
  createWindowsOfflineDownloadRefsService,
  DEFAULT_WINDOWS_OFFLINE_TRANSFER_LEASE_MS,
  DownloadReferenceError,
  isValidWindowsOfflineDownloadReference,
  logReferenceFailure,
  validateArtifactStorageFileName,
  type WindowsOfflineDownloadRefsService,
} from '../services/windows-offline-installer-download-refs.service.js';
import { sanitizeWindowsInstallerFileName } from '../services/windows-offline-installer-artifact.service.js';
import {
  hashFileSha256,
  isReusableWindowsOfflineDownloadReference,
  verifyReusableWindowsOfflineDownloadReference,
} from '../lib/windows-offline-installer.js';
import { getJwtSecret } from '../lib/auth-config.js';
import { resolveWindowsOfflineInstallerArtifactsDir } from '../lib/windows-offline-installer-config.js';
import { logger } from '../lib/logger.js';

type WindowsOfflineInstallerIntervalHandle = ReturnType<typeof setInterval>;
type WindowsOfflineInstallerSetInterval = (
  callback: () => void,
  delay: number
) => WindowsOfflineInstallerIntervalHandle;
type WindowsOfflineInstallerClearInterval = (handle: WindowsOfflineInstallerIntervalHandle) => void;

export interface WindowsOfflineInstallerRouteDeps {
  refs: Pick<
    WindowsOfflineDownloadRefsService,
    'consumeAttempt' | 'releaseAttempt' | 'markConsumed'
  > &
    Partial<Pick<WindowsOfflineDownloadRefsService, 'renewAttempt' | 'transferLeaseMs'>>;
  clearIntervalImpl?: WindowsOfflineInstallerClearInterval;
  downloadSecret?: string;
  resolveArtifactPath: (artifactStorageFileName: string) => string;
  setIntervalImpl?: WindowsOfflineInstallerSetInterval;
}

const STATUS_BY_CODE: Record<DownloadReferenceError['code'], number> = {
  INVALID: 404,
  EXPIRED: 410,
  EXHAUSTED: 410,
  CONSUMED: 410,
};

function sendSafeError(res: Parameters<RequestHandler>[1], status: number, error: string): void {
  if (!res.headersSent) res.status(status).json({ error });
}

/**
 * Serves an opaque, short-lived reference. The attempt is reserved before
 * opening the file, but the reference is consumed only after the complete
 * response has finished. Aborted streams release their active-transfer slot;
 * their bounded retry budget remains consumed.
 */
export function createWindowsOfflineInstallerDownloadHandler(
  deps: WindowsOfflineInstallerRouteDeps
): RequestHandler {
  const logReusableFailure = (): void => {
    logger.warn('offline_installer_artifact_unavailable', { code: 'ARTIFACT_INVALID' });
  };

  const serveReusableReference = (reference: string, res: Parameters<RequestHandler>[1]): void => {
    let secret: string;
    try {
      secret = deps.downloadSecret ?? getJwtSecret();
    } catch {
      sendSafeError(res, 500, 'Download failed');
      return;
    }

    const verified = verifyReusableWindowsOfflineDownloadReference(reference, secret);
    if (!verified.ok) {
      sendSafeError(
        res,
        verified.reason === 'EXPIRED' ? 410 : 404,
        'Download reference unavailable'
      );
      return;
    }

    void Promise.resolve()
      .then(async () => {
        let artifactPath: string;
        try {
          artifactPath = deps.resolveArtifactPath(verified.artifactStorageFileName);
        } catch {
          logReusableFailure();
          sendSafeError(res, 404, 'Installer artifact unavailable');
          return;
        }

        let artifactStat;
        try {
          await access(artifactPath);
          artifactStat = await stat(artifactPath);
          if (!artifactStat.isFile()) throw new Error('not a file');

          const metadataPath = path.join(
            path.dirname(artifactPath),
            `.${path.basename(artifactPath)}.json`
          );
          const metadata = JSON.parse(await readFile(metadataPath, 'utf8')) as {
            sha256?: unknown;
            size?: unknown;
            fileName?: unknown;
          };
          if (
            typeof metadata.sha256 !== 'string' ||
            typeof metadata.size !== 'number' ||
            metadata.size !== artifactStat.size ||
            metadata.fileName !== 'OpenPath-Windows-Setup.exe'
          ) {
            throw new Error('cache metadata mismatch');
          }
          const artifactHash = await hashFileSha256(artifactPath);
          if (artifactHash !== metadata.sha256) throw new Error('artifact checksum mismatch');
        } catch {
          logReusableFailure();
          sendSafeError(res, 404, 'Installer artifact unavailable');
          return;
        }

        res.status(200);
        res.setHeader('Content-Type', 'application/octet-stream');
        res.setHeader('Content-Disposition', 'attachment; filename="OpenPath-Windows-Setup.exe"');
        res.setHeader('Cache-Control', 'no-store');
        res.setHeader('X-Content-Type-Options', 'nosniff');
        res.setHeader('Content-Length', String(artifactStat.size));

        const stream = createReadStream(artifactPath);
        stream.on('error', () => {
          logger.warn('offline_installer_download_stream_failed', { code: 'STREAM_FAILED' });
          if (!res.destroyed) res.destroy();
        });
        res.on('close', () => {
          if (!res.writableFinished && !stream.destroyed) stream.destroy();
        });
        stream.pipe(res);
      })
      .catch(() => {
        logger.error('offline_installer_download_failed', { code: 'DOWNLOAD_FAILED' });
        sendSafeError(res, 500, 'Download failed');
      });
  };

  return (req, res): void => {
    const reference = req.query.ref;
    if (typeof reference === 'string' && isReusableWindowsOfflineDownloadReference(reference)) {
      serveReusableReference(reference, res);
      return;
    }
    if (typeof reference !== 'string' || !isValidWindowsOfflineDownloadReference(reference)) {
      // The public contract distinguishes invalid request syntax from a valid
      // opaque reference that is not present in storage. Do not include the
      // supplied value in the response or logs.
      sendSafeError(res, 400, 'Download reference unavailable');
      return;
    }

    void Promise.resolve()
      .then(() => deps.refs.consumeAttempt(reference))
      .then(async (record) => {
        const transferId = record.transferId;
        if (!transferId) {
          logger.error('offline_installer_reference_attempt_missing_lease', {
            code: 'ATTEMPT_LEASE_MISSING',
          });
          sendSafeError(res, 500, 'Download failed');
          return;
        }
        let attemptSettled = false;
        let stopLeaseRenewal = (): void => undefined;
        const releaseActiveAttempt = (): void => {
          if (attemptSettled) return;
          attemptSettled = true;
          stopLeaseRenewal();
          void Promise.resolve()
            .then(() => deps.refs.releaseAttempt(reference, transferId))
            .catch(() => {
              logger.error('offline_installer_reference_attempt_release_failed', {
                code: 'ATTEMPT_RELEASE_FAILED',
              });
            });
        };

        let artifactPath: string;
        try {
          artifactPath = deps.resolveArtifactPath(
            validateArtifactStorageFileName(record.artifactStorageFileName)
          );
        } catch {
          releaseActiveAttempt();
          logger.warn('offline_installer_artifact_unavailable', { code: 'ARTIFACT_INVALID' });
          sendSafeError(res, 404, 'Installer artifact unavailable');
          return;
        }
        let artifactStat;
        try {
          await access(artifactPath);
          artifactStat = await stat(artifactPath);
          if (!artifactStat.isFile() || artifactStat.size !== record.artifactSize) {
            throw new Error('artifact identity mismatch');
          }
          const artifactHash = await hashFileSha256(artifactPath);
          if (artifactHash !== record.artifactSha256) {
            throw new Error('artifact checksum mismatch');
          }
        } catch {
          releaseActiveAttempt();
          logger.warn('offline_installer_artifact_unavailable', { code: 'ARTIFACT_INVALID' });
          sendSafeError(res, 404, 'Installer artifact unavailable');
          return;
        }

        const fileName = sanitizeWindowsInstallerFileName(record.classroomName);
        res.status(200);
        res.setHeader('Content-Type', 'application/octet-stream');
        res.setHeader('Content-Disposition', `attachment; filename="${fileName}"`);
        res.setHeader('Cache-Control', 'no-store');
        res.setHeader('X-Content-Type-Options', 'nosniff');
        res.setHeader('Content-Length', String(artifactStat.size));

        const stream = createReadStream(artifactPath);
        let streamEnded = false;
        let streamFailed = false;
        let responseClosed = false;

        if (deps.refs.renewAttempt) {
          const setIntervalImpl = deps.setIntervalImpl ?? setInterval;
          const clearIntervalImpl = deps.clearIntervalImpl ?? clearInterval;
          const leaseMs = deps.refs.transferLeaseMs ?? DEFAULT_WINDOWS_OFFLINE_TRANSFER_LEASE_MS;
          const renewalIntervalMs = Math.max(1_000, Math.floor(leaseMs / 3));
          let renewalInFlight = false;
          const renewLease = (): void => {
            if (attemptSettled || renewalInFlight) return;
            renewalInFlight = true;
            const renewAttempt = deps.refs.renewAttempt;
            void Promise.resolve()
              .then(() => renewAttempt?.(reference, transferId))
              .then((renewed) => {
                if (!renewed && !attemptSettled) {
                  logger.error('offline_installer_reference_lease_expired', {
                    code: 'LEASE_EXPIRED',
                  });
                  stream.destroy(new Error('transfer lease expired'));
                }
              })
              .catch(() => {
                if (!attemptSettled) {
                  logger.error('offline_installer_reference_lease_renewal_failed', {
                    code: 'LEASE_RENEWAL_FAILED',
                  });
                  stream.destroy(new Error('transfer lease renewal failed'));
                }
              })
              .finally(() => {
                renewalInFlight = false;
              });
          };
          const renewalTimer = setIntervalImpl(renewLease, renewalIntervalMs);
          stopLeaseRenewal = (): void => {
            clearIntervalImpl(renewalTimer);
            stopLeaseRenewal = (): void => undefined;
          };
          const unref = (renewalTimer as unknown as { unref?: () => void }).unref;
          if (typeof unref === 'function') unref.call(renewalTimer);
        }

        const finalizeSuccessfulDownload = (): void => {
          if (
            attemptSettled ||
            streamFailed ||
            responseClosed ||
            !streamEnded ||
            !res.writableFinished
          ) {
            return;
          }
          attemptSettled = true;
          stopLeaseRenewal();
          void Promise.resolve()
            .then(() => deps.refs.markConsumed(reference, transferId))
            .then((canRemoveArtifact) =>
              canRemoveArtifact ? rm(artifactPath, { force: true }) : undefined
            )
            .catch(() => {
              logger.error('offline_installer_reference_consume_mark_failed', {
                code: 'CONSUME_MARK_FAILED',
              });
              void Promise.resolve()
                .then(() => deps.refs.releaseAttempt(reference, transferId))
                .catch(() => {
                  logger.error('offline_installer_reference_attempt_release_failed', {
                    code: 'ATTEMPT_RELEASE_FAILED',
                  });
                });
            });
        };

        stream.on('end', () => {
          streamEnded = true;
          finalizeSuccessfulDownload();
        });
        stream.on('error', () => {
          streamFailed = true;
          releaseActiveAttempt();
          logger.warn('offline_installer_download_stream_failed', { code: 'STREAM_FAILED' });
          if (!res.destroyed) res.destroy();
        });
        res.on('finish', finalizeSuccessfulDownload);
        res.on('close', () => {
          if (!res.writableFinished) {
            responseClosed = true;
            releaseActiveAttempt();
            if (!stream.destroyed) stream.destroy();
          }
        });

        stream.pipe(res);
      })
      .catch((error: unknown) => {
        if (error instanceof DownloadReferenceError) {
          logReferenceFailure(error.code);
          sendSafeError(res, STATUS_BY_CODE[error.code], 'Download reference unavailable');
          return;
        }
        logger.error('offline_installer_download_failed', { code: 'DOWNLOAD_FAILED' });
        sendSafeError(res, 500, 'Download failed');
      });
  };
}

export interface RegisterWindowsOfflineInstallerRouteOptions {
  artifactsDir?: string;
  refs?: WindowsOfflineDownloadRefsService;
}

export function registerWindowsOfflineInstallerRoutes(
  app: express.Express,
  options: RegisterWindowsOfflineInstallerRouteOptions = {}
): void {
  const artifactsDir = path.resolve(
    options.artifactsDir ?? resolveWindowsOfflineInstallerArtifactsDir()
  );
  const refs = options.refs ?? createWindowsOfflineDownloadRefsService();
  app.get(
    '/api/windows-offline-installer/download',
    createWindowsOfflineInstallerDownloadHandler({
      refs,
      resolveArtifactPath: (artifactStorageFileName) =>
        path.join(artifactsDir, validateArtifactStorageFileName(artifactStorageFileName)),
    })
  );
}
