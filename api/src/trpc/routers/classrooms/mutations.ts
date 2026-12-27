import ClassroomService from '../../../services/classroom.service.js';
import * as ClassroomAppsService from '../../../services/classroom-apps.service.js';
import * as ExclusiveAccessService from '../../../services/classroom-exclusive-access.service.js';
import * as VmInternetService from '../../../services/classroom-vm-internet.service.js';
import type { Context } from '../../context.js';
import {
  adminProcedure,
  publicProcedure,
  requireEnrollmentTokenAccess,
  teacherProcedure,
} from '../../trpc.js';
import {
  allowVmInternetInputSchema,
  approveAppRequestInputSchema,
  classroomBulkRemovalInputSchema,
  classroomIdSchema,
  createClassroomExemptionInputSchema,
  createClassroomInputSchema,
  createOperationalClassroomExemptionInputSchema,
  deleteExemptionInputSchema,
  deleteMachineInputSchema,
  machineDecommissionInputSchema,
  registerMachineInputSchema,
  rejectAppRequestInputSchema,
  removeApprovedAppInputSchema,
  setActiveGroupInputSchema,
  setExclusiveTeacherInputSchema,
  setFavoriteClassroomInputSchema,
  setVmInternetDefaultInputSchema,
  updateClassroomInputSchema,
  vmInternetClassroomInputSchema,
} from './schemas.js';
import {
  throwClassroomServiceError,
  toCreateClassroomInput,
  toUpdateClassroomData,
} from './shared.js';
import { refusal } from '../../../lib/trpc-errors.js';

async function resolveEnrollmentRegistration(
  request: Context['req'],
  input: {
    hostname: string;
    classroomId?: string | undefined;
    classroomName?: string | undefined;
    version?: string | undefined;
  }
): Promise<{
  hostname: string;
  classroomId: string;
  classroomName: string;
  version?: string | undefined;
}> {
  const enrollment = await requireEnrollmentTokenAccess(request);

  if (input.classroomId && input.classroomId !== enrollment.classroomId) {
    throw refusal(
      'FORBIDDEN',
      'Enrollment token is not valid for this classroom',
      'enrollment_token_mismatch'
    );
  }

  if (input.classroomName && input.classroomName !== enrollment.classroomName) {
    throw refusal(
      'FORBIDDEN',
      'Enrollment token is not valid for this classroom',
      'enrollment_token_mismatch'
    );
  }

  return {
    ...input,
    classroomId: enrollment.classroomId,
    classroomName: enrollment.classroomName,
  };
}

export const classroomMutationProcedures = {
  setFavorite: teacherProcedure
    .input(setFavoriteClassroomInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomService.setFavoriteClassroom(ctx.user, input);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  create: adminProcedure.input(createClassroomInputSchema).mutation(async ({ input }) => {
    const result = await ClassroomService.createClassroom(toCreateClassroomInput(input));
    if (!result.ok) {
      throwClassroomServiceError(result.error);
    }
    return result.data;
  }),

  update: adminProcedure.input(updateClassroomInputSchema).mutation(async ({ input }) => {
    const result = await ClassroomService.updateClassroom(input.id, toUpdateClassroomData(input));
    if (!result.ok) {
      throwClassroomServiceError(result.error);
    }
    return result.data;
  }),

  setExclusiveTeacher: adminProcedure
    .input(setExclusiveTeacherInputSchema)
    .mutation(async ({ input }) => {
      const result = await ExclusiveAccessService.setExclusiveTeacher(input);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  setActiveGroup: teacherProcedure
    .input(setActiveGroupInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomService.setClassroomActiveGroup(ctx.user, input);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  createExemption: teacherProcedure
    .input(createClassroomExemptionInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomService.createExemptionForClassroom(ctx.user, {
        ...input,
        createdBy: ctx.user.sub,
      });
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  createOperationalExemption: teacherProcedure
    .input(createOperationalClassroomExemptionInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomService.createOperationalExemptionForClassroom(ctx.user, {
        ...input,
        createdBy: ctx.user.sub,
      });
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  deleteExemption: teacherProcedure
    .input(deleteExemptionInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomService.deleteExemptionForClassroom(ctx.user, input.id);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  delete: adminProcedure.input(classroomIdSchema).mutation(async ({ input }) => {
    const result = await ClassroomService.deleteClassroom(input.id);
    if (!result.ok) {
      throwClassroomServiceError(result.error);
    }
    return result.data;
  }),

  registerMachine: publicProcedure
    .input(registerMachineInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomService.registerMachine(
        await resolveEnrollmentRegistration(ctx.req, input)
      );
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }

      const roomResult = await ClassroomService.getClassroom(result.data.classroomId);
      return {
        machine: result.data,
        classroom: roomResult.ok ? roomResult.data : null,
      };
    }),

  deleteMachine: adminProcedure.input(deleteMachineInputSchema).mutation(async ({ input }) => {
    const result = await ClassroomService.deleteMachine(input.hostname);
    if (!result.ok) {
      throwClassroomServiceError(result.error);
    }
    return result.data;
  }),

  requestMachineDecommission: adminProcedure
    .input(machineDecommissionInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomService.requestMachineDecommission(
        input.machineId,
        input.classroomId,
        ctx.user.sub
      );
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  cancelMachineDecommission: adminProcedure
    .input(machineDecommissionInputSchema)
    .mutation(async ({ input }) => {
      const result = await ClassroomService.cancelMachineDecommission(
        input.machineId,
        input.classroomId
      );
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  forgetMachine: adminProcedure
    .input(machineDecommissionInputSchema)
    .mutation(async ({ input }) => {
      const result = await ClassroomService.forgetMachine(input.machineId, input.classroomId);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  requestClassroomMachinesDecommission: adminProcedure
    .input(classroomBulkRemovalInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomService.requestClassroomMachinesDecommission(
        input.classroomId,
        ctx.user.sub
      );
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  forgetClassroomMachines: adminProcedure
    .input(classroomBulkRemovalInputSchema)
    .mutation(async ({ input }) => {
      const result = await ClassroomService.forgetClassroomMachines(input.classroomId);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  approveAppRequest: teacherProcedure
    .input(approveAppRequestInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomAppsService.approveClassroomAppRequestForUser(
        ctx.user,
        input.requestId
      );
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  rejectAppRequest: teacherProcedure
    .input(rejectAppRequestInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomAppsService.rejectClassroomAppRequestForUser(ctx.user, input);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  removeApprovedApp: teacherProcedure
    .input(removeApprovedAppInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await ClassroomAppsService.removeClassroomApprovedAppForUser(
        ctx.user,
        input.approvedAppId
      );
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  allowVmInternet: teacherProcedure
    .input(allowVmInternetInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await VmInternetService.allowVmInternetForUser(ctx.user, input);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  blockVmInternet: teacherProcedure
    .input(vmInternetClassroomInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await VmInternetService.blockVmInternetForUser(ctx.user, input.classroomId);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  setVmInternetDefault: adminProcedure
    .input(setVmInternetDefaultInputSchema)
    .mutation(async ({ input, ctx }) => {
      const result = await VmInternetService.setVmInternetDefaultForUser(ctx.user, input);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),
};
