import {
  clearClassroomExclusiveAccess,
  listDisplacedReservations,
  setClassroomExclusiveTeacher,
  type DisplacedReservation,
} from '@openpath/domain-db/classroom-exclusive-access';

import { db } from '../db/index.js';
import * as classroomStorage from '../lib/classroom-storage.js';
import { hasRole } from '../lib/role-storage.js';
import DomainEventsService from './domain-events.service.js';
import type { ClassroomResult } from './classroom-service-shared.js';

export interface DisplacedReservationDto extends Omit<DisplacedReservation, 'startAt' | 'endAt'> {
  startAt: string | null;
  endAt: string | null;
}

export interface SetExclusiveTeacherResult {
  exclusiveAccess: boolean;
  exclusiveTeacherId: string | null;
  removedReservations: number;
}

const CLASSROOM_NOT_FOUND = {
  ok: false,
  error: { code: 'NOT_FOUND', message: 'Classroom not found', reason: 'classroom_not_found' },
} as const;

const NOT_A_TEACHER = {
  ok: false,
  error: {
    code: 'BAD_REQUEST',
    message: 'EXCLUSIVE_ACCESS_NOT_A_TEACHER',
    reason: 'not_a_teacher',
  },
} as const;

/** Reservations that giving the classroom to this teacher would delete. */
export async function previewExclusiveTeacher(input: {
  classroomId: string;
  teacherId: string;
}): Promise<ClassroomResult<{ reservations: DisplacedReservationDto[] }>> {
  if (!(await classroomStorage.getClassroomById(input.classroomId))) return CLASSROOM_NOT_FOUND;
  if (!(await hasRole(input.teacherId, 'teacher'))) return NOT_A_TEACHER;

  const reservations = await listDisplacedReservations(db, { ...input, now: new Date() });
  return {
    ok: true,
    data: {
      reservations: reservations.map((reservation) => ({
        ...reservation,
        startAt: reservation.startAt?.toISOString() ?? null,
        endAt: reservation.endAt?.toISOString() ?? null,
      })),
    },
  };
}

/** Gives the classroom to one teacher, or shares it again with `teacherId: null`. */
export async function setExclusiveTeacher(input: {
  classroomId: string;
  teacherId: string | null;
  confirmedReservationIds: readonly string[];
}): Promise<ClassroomResult<SetExclusiveTeacherResult>> {
  const { classroomId, teacherId, confirmedReservationIds } = input;
  if (teacherId === null) {
    if (!(await clearClassroomExclusiveAccess(db, classroomId))) return CLASSROOM_NOT_FOUND;
    return {
      ok: true,
      data: { exclusiveAccess: false, exclusiveTeacherId: null, removedReservations: 0 },
    };
  }

  if (!(await hasRole(teacherId, 'teacher'))) return NOT_A_TEACHER;

  const result = await DomainEventsService.withQueuedEvents(async (events) => {
    const outcome = await setClassroomExclusiveTeacher(db, {
      classroomId,
      teacherId,
      confirmedReservationIds,
      now: new Date(),
    });
    // Deleting a reservation can change the group that applies right now.
    if (outcome.status === 'updated' && outcome.removedReservations > 0) {
      events.publishClassroomChanged(classroomId);
    }
    return outcome;
  });

  if (result.status === 'not_found') return CLASSROOM_NOT_FOUND;
  if (result.status === 'unconfirmed_reservations') {
    return {
      ok: false,
      error: {
        code: 'CONFLICT',
        message: 'EXCLUSIVE_ACCESS_UNCONFIRMED_RESERVATIONS',
        reason: 'unconfirmed_reservations',
      },
    };
  }
  return {
    ok: true,
    data: {
      exclusiveAccess: true,
      exclusiveTeacherId: teacherId,
      removedReservations: result.removedReservations,
    },
  };
}
