import { TRPCError } from '@trpc/server';
import { z } from 'zod';

import { getPublicBaseUrl } from '../../lib/server-asset-http.js';
import {
  createWindowsOfflineInstallerService,
  WindowsOfflineInstallerError,
} from '../../services/windows-offline-installer-artifact.service.js';
import { adminProcedure, router } from '../trpc.js';

const generateInput = z.object({
  classroomId: z.string().min(1).max(128).optional(),
});

function toTrpcError(error: unknown): TRPCError {
  if (error instanceof WindowsOfflineInstallerError) {
    if (error.code === 'NOT_FOUND') {
      return new TRPCError({ code: 'NOT_FOUND', message: 'Classroom not found' });
    }
    if (error.code === 'FORBIDDEN') {
      return new TRPCError({ code: 'FORBIDDEN', message: 'Admin access required' });
    }
    if (error.code === 'UNAUTHORIZED') {
      return new TRPCError({ code: 'UNAUTHORIZED', message: 'Authentication required' });
    }
  }
  return new TRPCError({
    code: 'INTERNAL_SERVER_ERROR',
    message: 'Failed to generate offline installer',
  });
}

export const windowsOfflineInstallerRouter = router({
  generate: adminProcedure.input(generateInput).mutation(async ({ ctx, input }) => {
    try {
      const artifact = await createWindowsOfflineInstallerService().generate({
        apiUrl: getPublicBaseUrl(ctx.req),
        ...(input.classroomId !== undefined ? { classroomId: input.classroomId } : {}),
        user: ctx.user,
      });

      return {
        fileName: artifact.fileName,
        version: artifact.version,
        sha256: artifact.sha256,
        downloadUrl: artifact.downloadUrl,
        downloadExpiresAt: artifact.downloadExpiresAt,
        reusable: artifact.reusable,
      };
    } catch (error) {
      throw toTrpcError(error);
    }
  }),
});
