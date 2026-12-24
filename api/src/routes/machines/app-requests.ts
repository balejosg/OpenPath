import type { Express, Request, Response } from 'express';
import {
  MachineAppRequestStatusResponseSchema,
  MachineAppRequestSubmitResponseSchema,
  MachineAppRequestSubmitSchema,
} from '@openpath/shared';

import { authenticateMachineRequestToken, getFirstParam } from '../../lib/server-request-auth.js';
import {
  getMachineAppRequestStatus,
  submitMachineAppRequest,
  type MachineClassroomAppError,
} from '../../services/classroom-apps.service.js';
import { createRouteHandler, sendJsonInternalError } from './helpers.js';

function sendAppRequestError(res: Response, error: MachineClassroomAppError): void {
  if (error.code === 'NEVER_APPROVABLE') {
    res.status(403).json({
      success: false,
      code: 'APP_NEVER_APPROVABLE',
      error: error.message,
    });
    return;
  }
  if (error.code === 'BAD_REQUEST') {
    res.status(400).json({
      success: false,
      code: 'APP_INVALID_IDENTITY',
      error: error.message,
    });
    return;
  }
  if (error.code === 'CONFLICT') {
    res.status(409).json({ success: false, error: error.message });
    return;
  }
  res.status(404).json({ success: false, error: error.message });
}

export function registerMachineAppRequestRoutes(app: Express): void {
  app.post(
    '/api/machines/app-requests',
    createRouteHandler(
      'Error submitting machine app request',
      sendJsonInternalError,
      async (req: Request, res: Response): Promise<void> => {
        const machine = await authenticateMachineRequestToken(req, res);
        if (!machine) {
          return;
        }

        const parsed = MachineAppRequestSubmitSchema.safeParse(req.body);
        if (!parsed.success) {
          res.status(400).json({
            success: false,
            code: 'APP_INVALID_IDENTITY',
            error: 'Invalid application request',
          });
          return;
        }

        const result = await submitMachineAppRequest(machine, parsed.data);
        if (!result.ok) {
          sendAppRequestError(res, result.error);
          return;
        }

        res.status(200).json(
          MachineAppRequestSubmitResponseSchema.parse({
            success: true,
            ...result.data,
          })
        );
      }
    )
  );

  app.get(
    '/api/machines/app-requests/:id',
    createRouteHandler(
      'Error reading machine app request status',
      sendJsonInternalError,
      async (req: Request, res: Response): Promise<void> => {
        const machine = await authenticateMachineRequestToken(req, res);
        if (!machine) {
          return;
        }

        const requestId = getFirstParam(req.params.id);
        if (!requestId) {
          res.status(404).json({ success: false, error: 'Application request not found' });
          return;
        }

        const result = await getMachineAppRequestStatus(machine, requestId);
        if (!result.ok) {
          sendAppRequestError(res, result.error);
          return;
        }

        res.status(200).json(
          MachineAppRequestStatusResponseSchema.parse({
            success: true,
            ...result.data,
          })
        );
      }
    )
  );
}
