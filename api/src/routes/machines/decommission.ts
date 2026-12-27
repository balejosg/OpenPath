import { MachineDecommissionAckInputSchema } from '@openpath/shared';
import type { Express, Request, Response } from 'express';

import { authenticateMachineToken } from '../../lib/server-request-auth.js';
import { acknowledgeMachineDecommission } from '../../services/classroom-machine-command.service.js';
import { createRouteHandler, sendJsonInternalError } from './helpers.js';
import { annotateRequestLog } from '@openpath/shared/request-log';

export function registerMachineDecommissionRoutes(app: Express): void {
  app.post(
    '/api/machines/decommission/ack',
    createRouteHandler(
      'Error acknowledging machine decommission',
      sendJsonInternalError,
      async (req: Request, res: Response): Promise<void> => {
        const machine = await authenticateMachineToken(req, res);
        if (!machine) {
          return;
        }

        const parsed = MachineDecommissionAckInputSchema.safeParse(req.body);
        if (!parsed.success) {
          res.status(400).json({ success: false, error: 'Invalid decommission acknowledgement' });
          return;
        }

        const result = await acknowledgeMachineDecommission(machine, parsed.data);
        if (!result.ok) {
          annotateRequestLog({ 'openpath.result.reason': result.error.reason });
          res.status(400).json({ success: false, error: result.error.message });
          return;
        }

        res.json({ success: true });
      }
    )
  );
}
