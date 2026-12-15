import { TRPCError } from '@trpc/server';
import { z } from 'zod';

import {
  EnrollmentPinError,
  getActiveClassroomPin,
  issueClassroomPin,
  revokeClassroomPin,
} from '../../services/enrollment-pin.service.js';
import { adminProcedure, router } from '../trpc.js';

const classroomPinInput = z.object({
  classroomId: z.string().min(1).max(128),
});

export function toTrpcError(error: unknown): TRPCError {
  if (error instanceof EnrollmentPinError) {
    if (error.code === 'FORBIDDEN') {
      return new TRPCError({ code: 'FORBIDDEN', message: 'Admin access required' });
    }
    if (error.code === 'NOT_FOUND') {
      return new TRPCError({ code: 'NOT_FOUND', message: 'Classroom not found' });
    }
    if (error.code === 'MISCONFIGURED') {
      return new TRPCError({
        code: 'INTERNAL_SERVER_ERROR',
        message: 'Enrollment PIN capability unavailable',
      });
    }
  }
  return new TRPCError({
    code: 'INTERNAL_SERVER_ERROR',
    message: 'Failed to manage enrollment PIN',
  });
}

function setNoStoreHeaders(ctx: {
  res: { setHeader: (name: string, value: string) => void };
}): void {
  ctx.res.setHeader('Cache-Control', 'no-store, max-age=0');
  ctx.res.setHeader('Pragma', 'no-cache');
}

export const enrollmentPinRouter = router({
  getActivePin: adminProcedure.input(classroomPinInput).query(async ({ ctx, input }) => {
    setNoStoreHeaders(ctx);
    try {
      return await getActiveClassroomPin({
        classroomId: input.classroomId,
        user: ctx.user,
      });
    } catch (error) {
      throw toTrpcError(error);
    }
  }),

  generatePin: adminProcedure.input(classroomPinInput).mutation(async ({ ctx, input }) => {
    setNoStoreHeaders(ctx);
    try {
      return await issueClassroomPin({
        classroomId: input.classroomId,
        user: ctx.user,
      });
    } catch (error) {
      throw toTrpcError(error);
    }
  }),

  revokePin: adminProcedure.input(classroomPinInput).mutation(async ({ ctx, input }) => {
    setNoStoreHeaders(ctx);
    try {
      return await revokeClassroomPin({
        classroomId: input.classroomId,
        user: ctx.user,
      });
    } catch (error) {
      throw toTrpcError(error);
    }
  }),
});
