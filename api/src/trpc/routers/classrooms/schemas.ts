import { z } from 'zod';

export const classroomIdSchema = z.object({ id: z.string() });

export const classroomListExemptionsSchema = z.object({
  classroomId: z.string().min(1),
});

export const setFavoriteClassroomInputSchema = z.object({
  classroomId: z.string().min(1),
  favorite: z.boolean(),
});

export const createClassroomInputSchema = z.object({
  name: z.string().min(1),
  displayName: z.string().optional(),
  defaultGroupId: z.string().optional(),
  captivePortalDomains: z.array(z.string()).optional(),
});

export const updateClassroomInputSchema = z.object({
  id: z.string(),
  displayName: z.string().optional(),
  defaultGroupId: z.string().nullable().optional(),
  captivePortalDomains: z.array(z.string()).optional(),
});

export const previewExclusiveTeacherInputSchema = z.object({
  classroomId: z.string().min(1),
  teacherId: z.string().min(1),
});

export const setExclusiveTeacherInputSchema = z.object({
  classroomId: z.string().min(1),
  /** Null shares the classroom again. */
  teacherId: z.string().min(1).nullable(),
  /** Reservations of other teachers that the administrator agreed to delete. */
  confirmedReservationIds: z.array(z.string().min(1)).max(1000).default([]),
});

export const setActiveGroupInputSchema = z
  .object({
    id: z.string(),
    groupId: z.string().nullable(),
    unrestricted: z.boolean().optional(),
  })
  .refine((input) => !(input.unrestricted === true && input.groupId !== null), {
    message: 'unrestricted cannot be combined with a groupId',
    path: ['unrestricted'],
  });

export const createClassroomExemptionInputSchema = z.object({
  machineId: z.string().min(1),
  classroomId: z.string().min(1),
  scheduleId: z.uuid(),
  groupId: z.string().min(1).nullable().optional(),
});

export const createOperationalClassroomExemptionInputSchema = z
  .object({
    machineId: z.string().min(1),
    classroomId: z.string().min(1),
    durationHours: z.number().int().min(1).max(24).optional(),
    durationMinutes: z
      .number()
      .int()
      .min(5)
      .max(24 * 60)
      .optional(),
    reason: z.string().trim().min(3).max(500),
    groupId: z.string().min(1).nullable().optional(),
  })
  .refine((input) => input.durationHours !== undefined || input.durationMinutes !== undefined, {
    message: 'Either durationHours or durationMinutes is required',
    path: ['durationHours'],
  });

export const deleteExemptionInputSchema = z.object({
  id: z.string().min(1),
});

export const registerMachineInputSchema = z.object({
  hostname: z.string().min(1),
  classroomId: z.string().optional(),
  classroomName: z.string().optional(),
  version: z.string().optional(),
});

export const listMachinesInputSchema = z.object({
  classroomId: z.string().optional(),
});

export const deleteMachineInputSchema = z.object({
  hostname: z.string(),
});

export const machineDecommissionInputSchema = z.object({
  machineId: z.string().min(1),
  classroomId: z.string().min(1),
});

export const classroomBulkRemovalInputSchema = z.object({
  classroomId: z.string().min(1),
});

export const listApprovedAppsInputSchema = z.object({
  classroomId: z.string().min(1),
});

export const listAppRequestsInputSchema = z.object({
  classroomId: z.string().min(1).optional(),
  status: z.enum(['pending', 'approved', 'rejected']).optional(),
  scope: z.enum(['own', 'all']).optional(),
});

export const approveAppRequestInputSchema = z.object({
  requestId: z.string().min(1),
});

export const rejectAppRequestInputSchema = z.object({
  requestId: z.string().min(1),
  note: z.string().max(500).optional(),
});

export const removeApprovedAppInputSchema = z.object({
  approvedAppId: z.string().min(1),
});

export const vmInternetClassroomInputSchema = z.object({
  classroomId: z.string().min(1),
});

export const allowVmInternetInputSchema = z.object({
  classroomId: z.string().min(1),
  duration: z.enum(['class', '1h', '2h', 'end_of_day']),
});

export const setVmInternetDefaultInputSchema = z.object({
  classroomId: z.string().min(1),
  blocked: z.boolean(),
});
