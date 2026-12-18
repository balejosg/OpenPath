import { z } from 'zod';

import {
  APP_CONTROL_INTERPRETER_WARNING_PRODUCTS,
  APP_CONTROL_NEVER_APPROVABLE_PRODUCTS,
  APP_CONTROL_NORMALIZATION_VECTORS,
} from './app-control-catalog.generated.js';

export { APP_CONTROL_NORMALIZATION_VECTORS };

function upperCodePointPreservingLength(value: string): string {
  let result = '';
  for (const codePoint of value) {
    const upper = codePoint.toUpperCase();
    result += Array.from(upper).length === 1 ? upper : codePoint;
  }
  return result;
}

export function normalizeAppIdentityKey(name: string): string {
  const compatibility = name.normalize('NFKC');
  const alphanumeric = compatibility.replace(/[^\p{L}\p{Nd}]/gu, '');
  return upperCodePointPreservingLength(alphanumeric);
}

const neverApprovableKeys = new Set(
  APP_CONTROL_NEVER_APPROVABLE_PRODUCTS.map((product) => normalizeAppIdentityKey(product))
);
const interpreterWarningKeys = new Set(
  APP_CONTROL_INTERPRETER_WARNING_PRODUCTS.map((product) => normalizeAppIdentityKey(product))
);

export function isNeverApprovableProduct(productName: string): boolean {
  return neverApprovableKeys.has(normalizeAppIdentityKey(productName));
}

export function hasInterpreterWarning(productName: string): boolean {
  return interpreterWarningKeys.has(normalizeAppIdentityKey(productName));
}

export function getPublisherOrganization(publisherName: string): string {
  const match = /(?:^|,\s*)O=([^,]+)/i.exec(publisherName);
  if (match !== null) {
    const organization = match[1];
    if (organization !== undefined && organization.trim().length > 0) {
      return organization.trim();
    }
  }
  return publisherName;
}

function hasForbiddenIdentityCharacter(value: string): boolean {
  if (/[*?\\/]/.test(value)) {
    return true;
  }
  for (let index = 0; index < value.length; index += 1) {
    const code = value.charCodeAt(index);
    if (code < 0x20) {
      return true;
    }
  }
  return false;
}

const identityText = z
  .string()
  .min(1)
  .max(1024)
  .refine((value) => value.trim().length > 0, 'identity value must not be blank')
  .refine(
    (value) => value !== '-' && value !== '*',
    'identity value must not be wildcard or unsigned'
  )
  .refine(
    (value) => !hasForbiddenIdentityCharacter(value),
    'identity value has forbidden characters'
  );

export const ClassroomAppIdentitySchema = z
  .object({
    publisherName: identityText.refine(
      (value) => /(?:^|,\s*)O=/i.test(value),
      'publisherName must contain an O= organization'
    ),
    productName: identityText,
  })
  .strict();
export type ClassroomAppIdentity = z.infer<typeof ClassroomAppIdentitySchema>;

export const ClassroomAppControlConfigSchema = z
  .object({
    approvedApplications: z.array(ClassroomAppIdentitySchema),
  })
  .strict();
export type ClassroomAppControlConfig = z.infer<typeof ClassroomAppControlConfigSchema>;

export const MachineAppRequestSubmitSchema = z
  .object({
    publisherName: identityText.refine(
      (value) => /(?:^|,\s*)O=/i.test(value),
      'publisherName must contain an O= organization'
    ),
    productName: identityText,
    displayName: z.string().min(1).max(255),
    sampleBinary: z.string().min(1).max(255),
    reason: z.string().max(200).optional(),
    clientVersion: z.string().max(50).optional(),
  })
  .strict();
export type MachineAppRequestSubmit = z.infer<typeof MachineAppRequestSubmitSchema>;

export const MachineAppRequestSubmitResponseSchema = z.object({
  success: z.literal(true),
  requestId: z.string().nullable(),
  status: z.enum(['pending', 'already_approved']),
  aggregated: z.boolean(),
});
export type MachineAppRequestSubmitResponse = z.infer<typeof MachineAppRequestSubmitResponseSchema>;

export const MachineAppRequestStatusResponseSchema = z.object({
  success: z.literal(true),
  status: z.enum(['pending', 'approved', 'rejected']),
  resolutionNote: z.string().nullable(),
});
export type MachineAppRequestStatusResponse = z.infer<typeof MachineAppRequestStatusResponseSchema>;

export const ClassroomApprovedAppSchema = z.object({
  id: z.string(),
  classroomId: z.string(),
  publisherName: z.string(),
  productName: z.string(),
  approvedBy: z.string(),
  approvedAt: z.string(),
  sourceRequestId: z.string().nullable(),
  publisherOrganization: z.string(),
  interpreterWarning: z.boolean(),
});
export type ClassroomApprovedApp = z.infer<typeof ClassroomApprovedAppSchema>;

export const ClassroomAppRequestSchema = z.object({
  id: z.string(),
  classroomId: z.string(),
  publisherName: z.string(),
  productName: z.string(),
  displayName: z.string(),
  sampleBinary: z.string(),
  reason: z.string().nullable(),
  clientVersion: z.string().nullable(),
  status: z.enum(['pending', 'approved', 'rejected']),
  requestCount: z.number().int(),
  machineHostnames: z.array(z.string()),
  createdAt: z.string(),
  updatedAt: z.string(),
  resolvedAt: z.string().nullable(),
  resolvedBy: z.string().nullable(),
  resolutionNote: z.string().nullable(),
  publisherOrganization: z.string(),
  interpreterWarning: z.boolean(),
});
export type ClassroomAppRequest = z.infer<typeof ClassroomAppRequestSchema>;
