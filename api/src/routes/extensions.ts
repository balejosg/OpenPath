import fs from 'node:fs';

import { getErrorMessage } from '@openpath/shared';
import type { Express, Response } from 'express';

import { logger } from '../lib/logger.js';
import { getFirefoxReleaseXpiFile, readFirefoxReleaseMetadata } from '../lib/server-assets.js';
import { getActiveCanaryFirefoxXpi } from '../services/agent-release.service.js';
import { annotateRequestLog } from '@openpath/shared/request-log';

const EXTENSION_VERSION_PATTERN = /^\d+(?:\.\d+){1,3}$/;
const EXTENSION_VERSION_MAX_LENGTH = 64;

export interface ExtensionRouteDependencies {
  getCanaryXpi: (version: string, extensionId: string) => Promise<Buffer | null>;
}

function parseRequestedVersion(value: unknown): string | null {
  return typeof value === 'string' &&
    value.length <= EXTENSION_VERSION_MAX_LENGTH &&
    EXTENSION_VERSION_PATTERN.test(value)
    ? value
    : null;
}

async function readCanaryXpi(
  version: string,
  extensionId: string,
  getCanaryXpi: ExtensionRouteDependencies['getCanaryXpi']
): Promise<Buffer | null> {
  try {
    return await getCanaryXpi(version, extensionId);
  } catch (error) {
    logger.warn('Failed to read the canary Firefox extension; serving the deployed one', {
      error: getErrorMessage(error),
      version,
    });
    return null;
  }
}

function sendXpi(res: Response, xpi: Buffer): void {
  res.type('application/x-xpinstall').send(xpi);
}

export function registerExtensionRoutes(
  app: Express,
  { getCanaryXpi }: ExtensionRouteDependencies = { getCanaryXpi: getActiveCanaryFirefoxXpi }
): void {
  // Agents ask for the version that ships with them (openpath_version). A canary
  // agent is ahead of the deployed XPI, so its exact version comes from the
  // active canary release, if it is the same extension as the deployed one; every
  // other request gets the deployed XPI.
  app.get('/api/extensions/firefox/openpath.xpi', async (req, res) => {
    const deployed = readFirefoxReleaseMetadata();
    if (!deployed) {
      annotateRequestLog({ 'openpath.result.reason': 'firefox_extension_unavailable' });
      res.status(404).type('text/plain').send('Firefox release extension package unavailable');
      return;
    }

    const requestedVersion = parseRequestedVersion(req.query.openpath_version);

    if (requestedVersion && requestedVersion !== deployed.version) {
      const canaryXpi = await readCanaryXpi(requestedVersion, deployed.extensionId, getCanaryXpi);
      if (canaryXpi) {
        sendXpi(res, canaryXpi);
        return;
      }
    }

    sendXpi(res, fs.readFileSync(getFirefoxReleaseXpiFile()));
  });
}
