import fs from 'node:fs';

import type { Express } from 'express';

import { getFirefoxReleaseXpiFile, readFirefoxReleaseMetadata } from '../lib/server-assets.js';

export function registerExtensionRoutes(app: Express): void {
  app.get('/api/extensions/firefox/openpath.xpi', (_req, res) => {
    if (!readFirefoxReleaseMetadata()) {
      res.status(404).type('text/plain').send('Firefox release extension package unavailable');
      return;
    }

    res.type('application/x-xpinstall').send(fs.readFileSync(getFirefoxReleaseXpiFile()));
  });
}
