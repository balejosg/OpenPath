/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 *
 * ClassroomService - Business logic for classroom and machine management
 */

export type {
  ClassroomAccessResult,
  ClassroomAccessScope,
  ClassroomMachineListItem,
  ClassroomResult,
  ClassroomServiceError,
  ClassroomStatus,
  ClassroomWithMachines,
  CreateClassroomInput,
  CreateMachineExemptionInput,
  CreateOperationalMachineExemptionInput,
  CurrentGroupSource,
  MachineExemptionInfo,
  MachineInfo,
  MachineRegistrationResult,
  MachineStatus,
  RegisterMachineInput,
  RotateMachineTokenResult,
  SetActiveGroupInput,
  UpdateClassroomData,
} from './classroom-service-shared.js';
export {
  ensureUserCanAccessClassroom,
  ensureUserCanEnrollClassroom,
} from './classroom-access.service.js';
export { getClassroom, getStats, listClassrooms, listMachines } from './classroom-query.service.js';
export { listFavoriteClassrooms, setFavoriteClassroom } from './classroom-favorites.service.js';
export {
  cancelMachineDecommission,
  forgetClassroomMachines,
  forgetMachine,
  requestClassroomMachinesDecommission,
  requestMachineDecommission,
} from './classroom-machine-command.service.js';
export {
  createClassroom,
  createExemptionForClassroom,
  createOperationalExemptionForClassroom,
  deleteClassroom,
  deleteExemptionForClassroom,
  deleteMachine,
  listExemptionsForClassroom,
  registerMachine,
  rotateMachineToken,
  setClassroomActiveGroup,
  updateClassroom,
} from './classroom-command.service.js';

import {
  ensureUserCanAccessClassroom,
  ensureUserCanEnrollClassroom,
} from './classroom-access.service.js';
import { getClassroom, getStats, listClassrooms, listMachines } from './classroom-query.service.js';
import { listFavoriteClassrooms, setFavoriteClassroom } from './classroom-favorites.service.js';
import {
  cancelMachineDecommission,
  forgetClassroomMachines,
  forgetMachine,
  requestClassroomMachinesDecommission,
  requestMachineDecommission,
} from './classroom-machine-command.service.js';
import {
  createClassroom,
  createExemptionForClassroom,
  createOperationalExemptionForClassroom,
  deleteClassroom,
  deleteExemptionForClassroom,
  deleteMachine,
  listExemptionsForClassroom,
  registerMachine,
  rotateMachineToken,
  setClassroomActiveGroup,
  updateClassroom,
} from './classroom-command.service.js';

export default {
  createClassroom,
  updateClassroom,
  setClassroomActiveGroup,
  createExemptionForClassroom,
  createOperationalExemptionForClassroom,
  deleteExemptionForClassroom,
  listExemptionsForClassroom,
  deleteClassroom,
  getStats,
  deleteMachine,
  forgetClassroomMachines,
  forgetMachine,
  requestClassroomMachinesDecommission,
  requestMachineDecommission,
  cancelMachineDecommission,
  listMachines,
  rotateMachineToken,
  registerMachine,
  listClassrooms,
  getClassroom,
  listFavoriteClassrooms,
  setFavoriteClassroom,
  ensureUserCanAccessClassroom,
  ensureUserCanEnrollClassroom,
};
