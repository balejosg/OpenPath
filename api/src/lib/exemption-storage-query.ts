import {
  getActiveExemptHostnamesByClassroom as getDomainActiveExemptHostnamesByClassroom,
  getActiveMachineExemption as getDomainActiveMachineExemption,
  getActiveMachineExemptionsByClassroom as getDomainActiveMachineExemptionsByClassroom,
  isMachineExempt as isDomainMachineExempt,
} from '@openpath/domain-db/machine-exemptions';
import { db } from '../db/index.js';
import type { ActiveMachineExemption } from './exemption-storage-shared.js';

export async function isMachineExempt(
  machineId: string,
  classroomId: string,
  now: Date = new Date()
): Promise<boolean> {
  return await isDomainMachineExempt(db, machineId, classroomId, now);
}

export async function getActiveMachineExemptionsByClassroom(
  classroomId: string,
  now: Date = new Date()
): Promise<ActiveMachineExemption[]> {
  return await getDomainActiveMachineExemptionsByClassroom(db, classroomId, now);
}

export async function getActiveExemptHostnamesByClassroom(
  classroomId: string,
  now: Date = new Date()
): Promise<ReadonlySet<string>> {
  return await getDomainActiveExemptHostnamesByClassroom(db, classroomId, now);
}

export async function getActiveMachineExemption(
  machineId: string,
  classroomId: string,
  now: Date = new Date()
): Promise<{ id: string; groupId: string | null; source: 'schedule' | 'operational' } | null> {
  return await getDomainActiveMachineExemption(db, machineId, classroomId, now);
}
