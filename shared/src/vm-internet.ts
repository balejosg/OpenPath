import { z } from 'zod';

/** "Internet and USB of virtual machines" setting delivered to an endpoint agent. */
export const MachineVmInternetConfigSchema = z.object({
  blocked: z.boolean(),
  allowedUntil: z.iso.datetime().nullable(),
});
export type MachineVmInternetConfig = z.infer<typeof MachineVmInternetConfigSchema>;

/** Values an agent may report under `configPosture.vmInternet`. */
export const VM_INTERNET_POSTURES = ['blocked', 'allowed', 'none', 'pending', 'failed'] as const;
export type VmInternetPosture = (typeof VM_INTERNET_POSTURES)[number];

export const ClassroomVmInternetStatusSchema = z.object({
  classroomId: z.string(),
  blockedByDefault: z.boolean(),
  allowedUntil: z.iso.datetime().nullable(),
  effective: z.enum(['blocked', 'allowed']),
  classActive: z.boolean(),
  classEndAvailable: z.boolean(),
  machines: z.object({
    total: z.number().int().nonnegative(),
    blocked: z.number().int().nonnegative(),
    allowed: z.number().int().nonnegative(),
    withoutVirtualBox: z.number().int().nonnegative(),
    pending: z.array(z.string()),
    failed: z.array(z.string()),
    unconfirmed: z.number().int().nonnegative(),
  }),
});
export type ClassroomVmInternetStatus = z.infer<typeof ClassroomVmInternetStatusSchema>;
