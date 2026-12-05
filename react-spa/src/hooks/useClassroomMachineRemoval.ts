import { useCallback, useEffect, useRef, useState } from 'react';
import type { Classroom } from '../types';
import { trpc } from '../lib/trpc';
import { reportError } from '../lib/reportError';
import { useT } from '../i18n/product-i18n';

export const DECOMMISSION_POLL_INTERVAL_MS = 10_000;

function hasActiveDecommission(classroom: Classroom | null): boolean {
  return (
    classroom?.machines?.some(
      (machine) =>
        machine.decommission?.state === 'pending' || machine.decommission?.state === 'started'
    ) ?? false
  );
}

export function useClassroomMachineRemoval(
  selectedClassroom: Classroom | null,
  refetchClassroom: () => Promise<unknown>
) {
  const t = useT();
  const [removalMutating, setRemovalMutating] = useState(false);
  const [removalError, setRemovalError] = useState<string | null>(null);
  const refetchRef = useRef(refetchClassroom);
  refetchRef.current = refetchClassroom;
  const inFlightRef = useRef(false);

  const classroomId = selectedClassroom?.id ?? null;
  const polling = hasActiveDecommission(selectedClassroom);

  useEffect(() => {
    setRemovalError(null);
  }, [classroomId]);

  useEffect(() => {
    if (!classroomId || !polling) {
      return;
    }
    const timer = setInterval(() => {
      void Promise.resolve(refetchRef.current()).catch((err: unknown) => {
        reportError('Failed to refresh decommission status:', err);
      });
    }, DECOMMISSION_POLL_INTERVAL_MS);
    return () => {
      clearInterval(timer);
    };
  }, [classroomId, polling]);

  const run = useCallback(
    async (
      machineId: string,
      mutate: (input: { machineId: string; classroomId: string }) => Promise<unknown>
    ) => {
      if (!classroomId || inFlightRef.current) {
        return;
      }
      inFlightRef.current = true;
      setRemovalMutating(true);
      setRemovalError(null);
      try {
        await mutate({ machineId, classroomId });
        await refetchRef.current();
      } catch (err) {
        reportError('Failed to remove machine:', err);
        setRemovalError(t('classrooms.machines.removal.error'));
      } finally {
        inFlightRef.current = false;
        setRemovalMutating(false);
      }
    },
    [classroomId, t]
  );

  const requestDecommission = useCallback(
    (machineId: string) =>
      run(machineId, (input) => trpc.classrooms.requestMachineDecommission.mutate(input)),
    [run]
  );
  const cancelDecommission = useCallback(
    (machineId: string) =>
      run(machineId, (input) => trpc.classrooms.cancelMachineDecommission.mutate(input)),
    [run]
  );
  const forgetMachine = useCallback(
    (machineId: string) => run(machineId, (input) => trpc.classrooms.forgetMachine.mutate(input)),
    [run]
  );

  return {
    requestDecommission,
    cancelDecommission,
    forgetMachine,
    removalMutating,
    removalError,
  };
}
