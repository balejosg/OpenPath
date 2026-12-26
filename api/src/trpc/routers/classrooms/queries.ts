import ClassroomService from '../../../services/classroom.service.js';
import * as ClassroomAppsService from '../../../services/classroom-apps.service.js';
import * as ExclusiveAccessService from '../../../services/classroom-exclusive-access.service.js';
import * as VmInternetService from '../../../services/classroom-vm-internet.service.js';
import { adminProcedure, teacherProcedure } from '../../trpc.js';
import {
  classroomIdSchema,
  classroomListExemptionsSchema,
  listAppRequestsInputSchema,
  listApprovedAppsInputSchema,
  listMachinesInputSchema,
  previewExclusiveTeacherInputSchema,
  vmInternetClassroomInputSchema,
} from './schemas.js';
import { throwClassroomServiceError } from './shared.js';

export const classroomQueryProcedures = {
  list: teacherProcedure.query(async ({ ctx }) => {
    return await ClassroomService.listClassrooms(ctx.user);
  }),

  get: teacherProcedure.input(classroomIdSchema).query(async ({ input, ctx }) => {
    const result = await ClassroomService.getClassroom(input.id, ctx.user);
    if (!result.ok) {
      throwClassroomServiceError(result.error);
    }
    return result.data;
  }),

  listFavorites: teacherProcedure.query(async ({ ctx }) => {
    return await ClassroomService.listFavoriteClassrooms(ctx.user);
  }),

  listExemptions: teacherProcedure
    .input(classroomListExemptionsSchema)
    .query(async ({ input, ctx }) => {
      const result = await ClassroomService.listExemptionsForClassroom(ctx.user, input.classroomId);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  stats: adminProcedure.query(async () => {
    return await ClassroomService.getStats();
  }),

  listMachines: adminProcedure.input(listMachinesInputSchema).query(async ({ input }) => {
    return await ClassroomService.listMachines(input.classroomId);
  }),

  previewExclusiveTeacher: adminProcedure
    .input(previewExclusiveTeacherInputSchema)
    .query(async ({ input }) => {
      const result = await ExclusiveAccessService.previewExclusiveTeacher(input);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  getVmInternet: teacherProcedure
    .input(vmInternetClassroomInputSchema)
    .query(async ({ input, ctx }) => {
      const result = await VmInternetService.getVmInternetForUser(ctx.user, input.classroomId);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  listApprovedApps: teacherProcedure
    .input(listApprovedAppsInputSchema)
    .query(async ({ input, ctx }) => {
      const result = await ClassroomAppsService.listClassroomApprovedAppsForUser(
        ctx.user,
        input.classroomId
      );
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),

  listAppRequests: teacherProcedure
    .input(listAppRequestsInputSchema)
    .query(async ({ input, ctx }) => {
      const result = await ClassroomAppsService.listClassroomAppRequestsForUser(ctx.user, input);
      if (!result.ok) {
        throwClassroomServiceError(result.error);
      }
      return result.data;
    }),
};
