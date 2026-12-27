import type { Request, Response } from 'express';

import * as classroomStorage from './classroom-storage.js';
import { verifyEnrollmentToken } from './enrollment-token.js';
import { annotateRequestLog } from '@openpath/shared/request-log';

export interface AuthenticatedEnrollment {
  classroomId: string;
  classroomName: string;
  enrollmentToken: string;
}

export async function authenticateEnrollmentToken(
  req: Request,
  res: Response
): Promise<AuthenticatedEnrollment | null> {
  const authHeader = req.headers.authorization;
  if (authHeader?.startsWith('Bearer ') !== true) {
    annotateRequestLog({ 'openpath.result.reason': 'missing_enrollment_token' });
    res.status(401).json({ success: false, error: 'Authorization header required' });
    return null;
  }

  const enrollmentToken = authHeader.slice(7);
  if (!enrollmentToken) {
    annotateRequestLog({ 'openpath.result.reason': 'missing_enrollment_token' });
    res.status(401).json({ success: false, error: 'Enrollment token required' });
    return null;
  }

  const payload = verifyEnrollmentToken(enrollmentToken);
  if (!payload) {
    annotateRequestLog({ 'openpath.result.reason': 'invalid_enrollment_token' });
    res.status(403).json({ success: false, error: 'Invalid enrollment token' });
    return null;
  }

  const classroom = await classroomStorage.getClassroomById(payload.classroomId);
  if (!classroom) {
    annotateRequestLog({ 'openpath.result.reason': 'classroom_not_found' });
    res.status(404).json({ success: false, error: 'Classroom not found' });
    return null;
  }

  annotateRequestLog({ 'openpath.classroom.id': classroom.id });
  return {
    classroomId: classroom.id,
    classroomName: classroom.name,
    enrollmentToken,
  };
}
