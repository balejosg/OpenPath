import {
  createOperationalMachineExemption as createDomainOperationalMachineExemption,
  createScheduleMachineExemption as createDomainScheduleMachineExemption,
  deleteMachineExemption as deleteDomainMachineExemption,
  getMachineExemptionById as getDomainMachineExemptionById,
} from '@openpath/domain-db/machine-exemptions';
import { db } from '../db/index.js';
import type {
  CreateMachineExemptionInput,
  CreateOperationalMachineExemptionInput,
  MachineExemptionRow,
} from './exemption-storage-shared.js';
import { getConfiguredScheduleTimeZone } from './schedule-clock.js';

export async function createMachineExemption(
  input: CreateMachineExemptionInput
): Promise<MachineExemptionRow> {
  return await createDomainScheduleMachineExemption(db, input, {
    timeZone: getConfiguredScheduleTimeZone(),
  });
}

export async function createOperationalMachineExemption(
  input: CreateOperationalMachineExemptionInput
): Promise<MachineExemptionRow> {
  return await createDomainOperationalMachineExemption(db, input);
}

export async function deleteMachineExemption(id: string): Promise<{ classroomId: string } | null> {
  return await deleteDomainMachineExemption(db, id);
}

export async function getMachineExemptionById(id: string): Promise<{
  id: string;
  classroomId: string;
  source: string;
  createdBy: string | null;
} | null> {
  return await getDomainMachineExemptionById(db, id);
}
