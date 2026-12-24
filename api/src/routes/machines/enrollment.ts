import type { Express, Request, Response } from 'express';

import { registerMachineWithToken } from '../../services/machine-registration.service.js';
import { createRouteHandler, sendJsonInternalError, sendMachineServiceError } from './helpers.js';

export function registerMachineEnrollmentRoutes(app: Express): void {
  app.post(
    '/api/machines/register',
    createRouteHandler(
      'Machine registration route failed',
      (res) => {
        sendJsonInternalError(res, 'Internal server error');
      },
      async (req: Request, res: Response): Promise<void> => {
        const { hostname, classroomName, classroomId, version } = req.body as {
          hostname?: string;
          classroomName?: string;
          classroomId?: string;
          version?: string;
        };

        const result = await registerMachineWithToken({
          authorizationHeader: req.headers.authorization,
          hostname,
          classroomName,
          classroomId,
          version,
        });
        if (!result.ok) {
          sendMachineServiceError(res, result.error);
          return;
        }

        res.json({
          success: true,
          machineHostname: result.data.machineHostname,
          reportedHostname: result.data.reportedHostname,
          whitelistUrl: result.data.whitelistUrl,
          requestToken: result.data.requestToken,
          classroomName: result.data.classroomName,
          classroomId: result.data.classroomId,
        });
      }
    )
  );
}
