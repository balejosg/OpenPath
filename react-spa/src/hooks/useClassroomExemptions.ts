import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import type {
  Classroom,
  ClassroomExemption,
  OneOffScheduleWithPermissions,
  ScheduleWithPermissions,
} from '../types';
import { trpc } from '../lib/trpc';
import { reportError } from '../lib/reportError';
import { useT, type ProductI18nKey } from '../i18n/product-i18n';
import {
  useScheduleBoundaryInvalidation,
  type ScheduleBoundaryLike,
} from './useScheduleBoundaryInvalidation';

interface UseClassroomExemptionsParams {
  selectedClassroom: Classroom | null;
  activeSchedule: ScheduleWithPermissions | OneOffScheduleWithPermissions | null;
  scheduleBoundarySources: readonly ScheduleBoundaryLike[];
  refetchClassrooms: () => Promise<Classroom[]>;
}

export function useClassroomExemptions({
  selectedClassroom,
  activeSchedule,
  scheduleBoundarySources,
  refetchClassrooms,
}: UseClassroomExemptionsParams) {
  const t = useT();
  const [exemptions, setExemptions] = useState<ClassroomExemption[]>([]);
  const [loadingExemptions, setLoadingExemptions] = useState(false);
  const [exemptionsErrorKey, setExemptionsError] = useState<ProductI18nKey | null>(null);
  const [exemptionMutating, setExemptionMutating] = useState<Partial<Record<string, boolean>>>({});

  // Read by late callers and late answers, so that neither puts another classroom's data
  // under the one that is shown.
  const selectedClassroomIdRef = useRef(selectedClassroom?.id);
  selectedClassroomIdRef.current = selectedClassroom?.id;

  const fetchExemptions = useCallback(async (classroomId: string) => {
    const isShown = () => classroomId === selectedClassroomIdRef.current;
    try {
      setLoadingExemptions(true);
      setExemptionsError(null);
      const result = await trpc.classrooms.listExemptions.query({ classroomId });
      if (!isShown()) return;
      setExemptions(result.exemptions);
    } catch (err) {
      reportError('Failed to fetch exemptions:', err);
      if (!isShown()) return;
      setExemptionsError('classroomExemptions.error.unableToLoad');
      setExemptions([]);
    } finally {
      if (isShown()) setLoadingExemptions(false);
    }
  }, []);

  const refetchExemptions = useCallback(async () => {
    if (selectedClassroomIdRef.current) await fetchExemptions(selectedClassroomIdRef.current);
  }, [fetchExemptions]);

  useEffect(() => {
    if (!selectedClassroom) {
      setExemptions([]);
      setExemptionsError(null);
      setLoadingExemptions(false);
      return;
    }

    void fetchExemptions(selectedClassroom.id);
  }, [selectedClassroom?.id, fetchExemptions, selectedClassroom]);

  const exemptionByMachineId = useMemo(() => {
    const map = new Map<string, ClassroomExemption>();
    exemptions.forEach((exemption) => {
      const existing = map.get(exemption.machineId);
      if (!existing || (existing.source === 'schedule' && exemption.source === 'operational')) {
        map.set(exemption.machineId, exemption);
      }
    });
    return map;
  }, [exemptions]);

  const setMachineExemptionMutating = useCallback((machineId: string, next: boolean) => {
    setExemptionMutating((prev) => ({ ...prev, [machineId]: next }));
  }, []);

  const handleCreateExemption = useCallback(
    async (machineId: string, groupId: string | null = null) => {
      if (!selectedClassroom || !activeSchedule) {
        return;
      }

      setMachineExemptionMutating(machineId, true);
      try {
        setExemptionsError(null);
        await trpc.classrooms.createExemption.mutate({
          machineId,
          classroomId: selectedClassroom.id,
          scheduleId: activeSchedule.id,
          groupId,
        });
        await refetchExemptions();
      } catch (err) {
        reportError('Failed to create exemption:', err);
        setExemptionsError('classroomExemptions.error.unableToRelease');
      } finally {
        setMachineExemptionMutating(machineId, false);
      }
    },
    [selectedClassroom, activeSchedule, refetchExemptions, setMachineExemptionMutating]
  );

  const handleDeleteExemption = useCallback(
    async (machineId: string) => {
      if (!selectedClassroom) {
        return;
      }

      const exemption = exemptionByMachineId.get(machineId);
      if (!exemption) {
        return;
      }

      setMachineExemptionMutating(machineId, true);
      try {
        setExemptionsError(null);
        await trpc.classrooms.deleteExemption.mutate({ id: exemption.id });
        await refetchExemptions();
      } catch (err) {
        reportError('Failed to delete exemption:', err);
        setExemptionsError('classroomExemptions.error.unableToRestore');
      } finally {
        setMachineExemptionMutating(machineId, false);
      }
    },
    [selectedClassroom, exemptionByMachineId, refetchExemptions, setMachineExemptionMutating]
  );

  const handleCreateOperationalExemption = useCallback(
    async (
      machineId: string,
      durationHours: number,
      reason: string,
      groupId: string | null,
      durationMinutes?: number
    ) => {
      if (!selectedClassroom) {
        return;
      }

      setMachineExemptionMutating(machineId, true);
      try {
        setExemptionsError(null);
        await trpc.classrooms.createOperationalExemption.mutate({
          machineId,
          classroomId: selectedClassroom.id,
          ...(durationMinutes !== undefined ? { durationMinutes } : { durationHours }),
          reason,
          groupId,
        });
        await refetchExemptions();
      } catch (err) {
        reportError('Failed to create operational exemption:', err);
        setExemptionsError('classroomExemptions.error.unableToCreate');
      } finally {
        setMachineExemptionMutating(machineId, false);
      }
    },
    [selectedClassroom, refetchExemptions, setMachineExemptionMutating]
  );

  useScheduleBoundaryInvalidation({
    schedules: scheduleBoundarySources,
    enabled:
      !!selectedClassroom &&
      !selectedClassroom.activeGroup &&
      !selectedClassroom.activeGroupUnrestricted,
    onBoundary: () => {
      void refetchClassrooms();
      if (selectedClassroom) {
        void fetchExemptions(selectedClassroom.id);
      }
    },
  });

  return {
    exemptionByMachineId,
    exemptionMutating,
    exemptionsError: exemptionsErrorKey ? t(exemptionsErrorKey) : null,
    handleCreateExemption,
    handleCreateOperationalExemption,
    handleDeleteExemption,
    loadingExemptions,
    setExemptionsError,
  };
}
