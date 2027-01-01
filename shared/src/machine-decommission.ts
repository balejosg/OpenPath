import { z } from 'zod';

import { ClassroomAppControlConfigSchema } from './app-control.js';
import { MachineVmInternetConfigSchema } from './vm-internet.js';

export const MachineDecommissionStateSchema = z.enum(['pending', 'started', 'failed']);
export type MachineDecommissionState = z.infer<typeof MachineDecommissionStateSchema>;

export const MachineDecommissionStatusSchema = z.object({
  state: MachineDecommissionStateSchema,
  requestedAt: z.iso.datetime(),
  startedAt: z.iso.datetime().nullable(),
  attempt: z.number().int().nullable(),
  failedAt: z.iso.datetime().nullable(),
  lastError: z.string().nullable(),
});
export type MachineDecommissionStatus = z.infer<typeof MachineDecommissionStatusSchema>;

export interface MachineDecommissionStateInput {
  commandId: string | null;
  startedAt: Date | string | null;
  failedAt: Date | string | null;
}

/** Derives the decommission state from stored columns: failed > started > pending > none. */
export function deriveMachineDecommissionState(
  row: MachineDecommissionStateInput
): MachineDecommissionState | null {
  if (row.failedAt !== null) return 'failed';
  if (row.startedAt !== null) return 'started';
  if (row.commandId !== null) return 'pending';
  return null;
}

export const MACHINE_DECOMMISSION_MAX_ATTEMPTS = 5;
export const MACHINE_DECOMMISSION_MAX_ERROR_LENGTH = 500;

export const MachineDecommissionAckInputSchema = z
  .object({
    commandId: z.uuid(),
    phase: z.enum(['started', 'completed', 'failed']),
    attempt: z.number().int().min(1).max(MACHINE_DECOMMISSION_MAX_ATTEMPTS).optional(),
    final: z.boolean().optional(),
    error: z.string().max(MACHINE_DECOMMISSION_MAX_ERROR_LENGTH).optional(),
  })
  .superRefine((value, ctx) => {
    if (value.phase !== 'failed') return;
    if (value.attempt === undefined) {
      ctx.addIssue({
        code: 'custom',
        path: ['attempt'],
        message: 'attempt is required when phase is failed',
      });
    }
    if (value.final === undefined) {
      ctx.addIssue({
        code: 'custom',
        path: ['final'],
        message: 'final is required when phase is failed',
      });
    }
  });
export type MachineDecommissionAckInput = z.infer<typeof MachineDecommissionAckInputSchema>;

export const MachineDecommissionDirectiveSchema = z.object({
  commandId: z.uuid(),
});
export type MachineDecommissionDirective = z.infer<typeof MachineDecommissionDirectiveSchema>;

export const MachineClientConfigResponseSchema = z.object({
  success: z.literal(true),
  captivePortalDomains: z.array(z.string()),
  decommission: MachineDecommissionDirectiveSchema.optional(),
  appControl: ClassroomAppControlConfigSchema.optional(),
  vmInternet: MachineVmInternetConfigSchema.optional(),
  branding: z
    .object({ name: z.string().nullable(), iconPath: z.string().nullable().optional() })
    .optional(),
  requestToken: z.string().optional(),
});
export type MachineClientConfigResponse = z.infer<typeof MachineClientConfigResponseSchema>;
