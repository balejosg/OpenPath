import {
  createClassroom,
  deleteClassroom,
  setClassroomActiveGroup,
  updateClassroom,
} from './classroom-classroom-command.service.js';
import {
  createOperationalExemptionForClassroom,
  createExemptionForClassroom,
  deleteExemptionForClassroom,
  listExemptionsForClassroom,
} from './classroom-exemption-command.service.js';
import {
  deleteMachine,
  forgetClassroomMachines,
  registerMachine,
  requestClassroomMachinesDecommission,
  rotateMachineToken,
} from './classroom-machine-command.service.js';

export {
  createClassroom,
  createExemptionForClassroom,
  createOperationalExemptionForClassroom,
  deleteClassroom,
  deleteExemptionForClassroom,
  deleteMachine,
  forgetClassroomMachines,
  listExemptionsForClassroom,
  registerMachine,
  requestClassroomMachinesDecommission,
  rotateMachineToken,
  setClassroomActiveGroup,
  updateClassroom,
};

export const ClassroomCommandService = {
  createClassroom,
  createExemptionForClassroom,
  createOperationalExemptionForClassroom,
  deleteClassroom,
  deleteExemptionForClassroom,
  deleteMachine,
  forgetClassroomMachines,
  listExemptionsForClassroom,
  registerMachine,
  requestClassroomMachinesDecommission,
  rotateMachineToken,
  setClassroomActiveGroup,
  updateClassroom,
};

export default ClassroomCommandService;
