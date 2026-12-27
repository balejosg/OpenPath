import type { Express, Request, Response } from 'express';

import { getFirstParam, verifyAccessTokenFromRequest } from '../lib/server-request-auth.js';
import { getPublicBaseUrl } from '../lib/server-assets.js';
import {
  buildLinuxEnrollmentBootstrap,
  buildWindowsEnrollmentBootstrap,
  issueEnrollmentTicket,
} from '../services/enrollment.service.js';
import { exchangeEnrollmentPin } from '../services/enrollment-pin.service.js';
import {
  createAsyncRouteHandler,
  sendJsonInternalError,
  sendTextInternalError,
} from './route-helpers.js';
import { annotateRequestLog } from '@openpath/shared/request-log';
import type { EnrollmentServiceError } from '../services/enrollment-service-shared.js';

function sendEnrollmentServiceErrorJson(res: Response, error: EnrollmentServiceError): void {
  annotateRequestLog({ 'openpath.result.reason': error.reason });
  const statusMap: Record<string, number> = {
    UNAUTHORIZED: 401,
    FORBIDDEN: 403,
    NOT_FOUND: 404,
    BAD_REQUEST: 400,
    MISCONFIGURED: 500,
  };
  res.status(statusMap[error.code] ?? 400).json({ success: false, error: error.message });
}

function sendEnrollmentServiceErrorText(res: Response, error: EnrollmentServiceError): void {
  annotateRequestLog({ 'openpath.result.reason': error.reason });
  const statusMap: Record<string, number> = {
    UNAUTHORIZED: 401,
    FORBIDDEN: 403,
    NOT_FOUND: 404,
    BAD_REQUEST: 400,
    MISCONFIGURED: 500,
  };
  res.status(statusMap[error.code] ?? 400).send(error.message);
}

function getTicketExpiresIn(
  body: unknown
): { ok: true; value: string | undefined } | { ok: false; message: string } {
  if (typeof body !== 'object' || body === null) return { ok: true, value: undefined };
  const raw = (body as Record<string, unknown>).expiresIn;
  if (raw === undefined) return { ok: true, value: undefined };
  if (typeof raw !== 'string' || raw.trim().length === 0) {
    return { ok: false, message: 'expiresIn must be a non-empty duration string' };
  }
  return { ok: true, value: raw };
}

function getEnrollmentPinFromBody(body: unknown): string {
  if (typeof body !== 'object' || body === null) return '';
  const pin = (body as Record<string, unknown>).pin;
  return typeof pin === 'string' ? pin : '';
}

export function registerEnrollmentRoutes(app: Express): void {
  app.post(
    '/api/enroll/pin/exchange',
    createAsyncRouteHandler(
      'Enrollment PIN exchange error',
      sendJsonInternalError,
      async (req: Request, res: Response): Promise<void> => {
        res.setHeader('Cache-Control', 'no-store, max-age=0');
        res.setHeader('Pragma', 'no-cache');
        res.setHeader('X-Content-Type-Options', 'nosniff');

        const result = await exchangeEnrollmentPin({
          pin: getEnrollmentPinFromBody(req.body),
        });
        if (!result.ok) {
          if (result.error.code === 'MISCONFIGURED') {
            res.status(503).json({
              success: false,
              error: 'Enrollment PIN capability unavailable',
            });
            return;
          }
          res.status(403).json({
            success: false,
            error: 'Invalid or expired enrollment PIN',
          });
          return;
        }

        res.json({
          success: true,
          classroomId: result.data.classroomId,
          classroomName: result.data.classroomName,
          enrollmentToken: result.data.enrollmentToken,
          expiresAt: result.data.expiresAt,
          captivePortalDomains: result.data.captivePortalDomains,
        });
      }
    )
  );

  app.post(
    '/api/enroll/:classroomId/ticket',
    createAsyncRouteHandler(
      'Enrollment ticket error',
      sendJsonInternalError,
      async (req: Request, res: Response): Promise<void> => {
        const decoded = await verifyAccessTokenFromRequest(req);
        if (!decoded) {
          res.status(401).json({ success: false, error: 'Authorization required' });
          return;
        }

        const expiresIn = getTicketExpiresIn(req.body);
        if (!expiresIn.ok) {
          res.status(400).json({ success: false, error: expiresIn.message });
          return;
        }

        const result = await issueEnrollmentTicket({
          user: decoded,
          classroomId: getFirstParam(req.params.classroomId) ?? '',
          ...(expiresIn.value !== undefined ? { expiresIn: expiresIn.value } : {}),
        });
        if (!result.ok) {
          sendEnrollmentServiceErrorJson(res, result.error);
          return;
        }

        res.setHeader('Cache-Control', 'no-store, max-age=0');
        res.setHeader('Pragma', 'no-cache');
        res.json({
          success: true,
          enrollmentToken: result.data.enrollmentToken,
          expiresAt: result.data.expiresAt,
          classroomId: result.data.classroomId,
          classroomName: result.data.classroomName,
        });
      }
    )
  );

  app.get(
    '/api/enroll/:classroomId',
    createAsyncRouteHandler(
      'Enrollment script error',
      sendTextInternalError,
      async (req: Request, res: Response): Promise<void> => {
        const classroomId = getFirstParam(req.params.classroomId);
        const result = await buildLinuxEnrollmentBootstrap({
          authorizationHeader: req.headers.authorization,
          classroomId: classroomId ?? '',
          publicUrl: getPublicBaseUrl(req),
        });
        if (!result.ok) {
          sendEnrollmentServiceErrorText(res, result.error);
          return;
        }

        res.setHeader('Content-Type', 'text/x-shellscript');
        res.setHeader('Cache-Control', 'no-store, max-age=0');
        res.setHeader('Pragma', 'no-cache');
        res.setHeader('X-Content-Type-Options', 'nosniff');
        res.setHeader('Content-Disposition', 'inline; filename="enroll.sh"');
        res.send(result.data.script);
      }
    )
  );

  app.get(
    '/api/enroll/:classroomId/windows.ps1',
    createAsyncRouteHandler(
      'Windows enrollment script error',
      sendTextInternalError,
      async (req: Request, res: Response): Promise<void> => {
        const result = await buildWindowsEnrollmentBootstrap({
          authorizationHeader: req.headers.authorization,
          classroomId: getFirstParam(req.params.classroomId) ?? '',
          publicUrl: getPublicBaseUrl(req),
        });
        if (!result.ok) {
          sendEnrollmentServiceErrorText(res, result.error);
          return;
        }

        res.setHeader('Content-Type', 'text/x-powershell');
        res.setHeader('Cache-Control', 'no-store, max-age=0');
        res.setHeader('Pragma', 'no-cache');
        res.setHeader('X-Content-Type-Options', 'nosniff');
        res.setHeader('Content-Disposition', 'inline; filename="enroll.ps1"');
        res.send(result.data.script);
      }
    )
  );
}
