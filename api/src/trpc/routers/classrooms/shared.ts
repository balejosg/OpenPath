import type {
  ClassroomServiceError,
  CreateClassroomInput,
  UpdateClassroomData,
} from '../../../services/classroom.service.js';
import { toServiceTrpcError } from '../../../lib/trpc-errors.js';

export function throwClassroomServiceError(error: ClassroomServiceError): never {
  throw toServiceTrpcError(error);
}

export function toCreateClassroomInput(input: {
  name: string;
  displayName?: string | undefined;
  defaultGroupId?: string | undefined;
  captivePortalDomains?: string[] | undefined;
}): CreateClassroomInput {
  return {
    name: input.name,
    displayName: input.displayName ?? input.name,
    ...(input.defaultGroupId !== undefined ? { defaultGroupId: input.defaultGroupId } : {}),
    ...(input.captivePortalDomains !== undefined
      ? { captivePortalDomains: input.captivePortalDomains }
      : {}),
  };
}

export function toUpdateClassroomData(input: {
  displayName?: string | undefined;
  defaultGroupId?: string | null | undefined;
  captivePortalDomains?: string[] | undefined;
}): UpdateClassroomData {
  return {
    ...(input.displayName !== undefined ? { displayName: input.displayName } : {}),
    ...(input.defaultGroupId !== undefined ? { defaultGroupId: input.defaultGroupId } : {}),
    ...(input.captivePortalDomains !== undefined
      ? { captivePortalDomains: input.captivePortalDomains }
      : {}),
  };
}
