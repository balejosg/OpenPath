import fs from 'node:fs';

import { getErrorMessage } from '@openpath/shared';

import {
  getFirefoxReleaseMetadataFile,
  getFirefoxReleaseXpiFile,
  type FirefoxReleaseMetadata,
} from './server-asset-roots.js';
import { logger } from './logger.js';

export function readFirefoxReleaseMetadata(): FirefoxReleaseMetadata | null {
  const metadataFile = getFirefoxReleaseMetadataFile();
  const xpiFile = getFirefoxReleaseXpiFile();
  if (!fs.existsSync(metadataFile) || !fs.existsSync(xpiFile)) {
    return null;
  }

  try {
    const raw = fs.readFileSync(metadataFile, 'utf8');
    const parsed = JSON.parse(raw) as Partial<FirefoxReleaseMetadata>;
    if (!parsed.extensionId || !parsed.version) {
      return null;
    }

    return {
      extensionId: parsed.extensionId,
      version: parsed.version,
    };
  } catch (error) {
    logger.warn('Failed to read Firefox release extension metadata', {
      error: getErrorMessage(error),
      path: metadataFile,
    });
    return null;
  }
}
