import { useCallback, useMemo, useState } from 'react';
import { trpc } from '../lib/trpc';
import {
  selectActiveClassroomRowsFromModels,
  selectClassroomControlConfirmation,
} from '../lib/classroom-selectors';
import { reportError } from '../lib/reportError';
import { getGroupLabel } from '../lib/groups';
import { CLASSROOM_UNRESTRICTED_SELECT_VALUE } from '../components/groups/GroupLabel';
import { useT } from '../i18n/product-i18n';
import { useAllowedGroups } from './useAllowedGroups';
import { useClassroomListModelsQuery } from './useClassroomsList';
import { useTeacherDashboardSchedules } from './useTeacherDashboardSchedules';
import { useFavoriteClassrooms } from './useFavoriteClassrooms';

export function useTeacherDashboardViewModel() {
  const t = useT();
  const shouldPoll = import.meta.env.MODE !== 'test';
  const {
    data: classrooms,
    loading: classroomsLoading,
    error: classroomsError,
    refetchClassrooms,
  } = useClassroomListModelsQuery({
    refetchIntervalMs: shouldPoll ? 30000 : false,
    refetchOnWindowFocus: shouldPoll,
  });
  const { favoriteIds: favoriteClassroomIds } = useFavoriteClassrooms();

  const {
    groups,
    groupById,
    isLoading: groupsLoading,
    error: groupsQueryError,
  } = useAllowedGroups();

  const {
    weeklySchedules,
    oneOffSchedules,
    loading: schedulesLoading,
    error: schedulesError,
    refetchSchedules: refetchMySchedules,
  } = useTeacherDashboardSchedules(classrooms);

  const groupsError = groupsQueryError ? t('teacherDashboard.error.loadGroups') : null;

  const [selectedClassroomForControl, setSelectedClassroomForControl] = useState('');
  const [selectedGroupForControl, setSelectedGroupForControl] = useState('');
  const [controlLoading, setControlLoading] = useState(false);
  const [controlError, setControlError] = useState<string | null>(null);
  const [controlConfirm, setControlConfirm] = useState<{
    classroomId: string;
    nextGroupId: string | null;
    nextUnrestricted: boolean;
    currentName: string;
    nextName: string;
  } | null>(null);

  const activeClassrooms = useMemo(
    () => selectActiveClassroomRowsFromModels(classrooms, groupById),
    [classrooms, groupById]
  );

  const classroomNameMap = useMemo(() => {
    const map = new Map<string, string>();
    for (const classroom of classrooms) {
      map.set(classroom.id, classroom.displayName || classroom.name);
    }
    return map;
  }, [classrooms]);

  const groupDisplayNameMap = useMemo(() => {
    const map = new Map<string, string>();
    for (const [id, group] of groupById) {
      map.set(id, getGroupLabel(group));
    }
    return map;
  }, [groupById]);

  const applyControlChange = useCallback(
    async (classroomId: string, nextGroupId: string | null, nextUnrestricted = false) => {
      setControlLoading(true);
      setControlError(null);
      try {
        await trpc.classrooms.setActiveGroup.mutate({
          id: classroomId,
          groupId: nextGroupId,
          ...(nextUnrestricted ? { unrestricted: true } : {}),
        });
        await refetchClassrooms();
        setSelectedClassroomForControl('');
        setSelectedGroupForControl('');
        return true;
      } catch (e) {
        reportError('Failed to apply active group:', e);
        setControlError(t('teacherDashboard.error.applyGroup'));
        return false;
      } finally {
        setControlLoading(false);
      }
    },
    [refetchClassrooms]
  );

  const handleTakeControl = useCallback(() => {
    if (!selectedClassroomForControl) return;

    const nextUnrestricted = selectedGroupForControl === CLASSROOM_UNRESTRICTED_SELECT_VALUE;
    const nextGroupId =
      nextUnrestricted || selectedGroupForControl === '' ? null : selectedGroupForControl;
    const confirmation = selectClassroomControlConfirmation({
      classrooms,
      groupById,
      classroomId: selectedClassroomForControl,
      nextGroupId,
      nextUnrestricted,
      t,
    });

    if (confirmation) {
      setControlConfirm(confirmation);
      return;
    }

    void applyControlChange(selectedClassroomForControl, nextGroupId, nextUnrestricted);
  }, [
    applyControlChange,
    classrooms,
    groupById,
    selectedClassroomForControl,
    selectedGroupForControl,
  ]);

  const handleReleaseClass = useCallback(
    async (classroomId: string) => {
      try {
        await trpc.classrooms.setActiveGroup.mutate({
          id: classroomId,
          groupId: null,
        });
        await refetchClassrooms();
      } catch (e) {
        reportError('Failed to release classroom:', e);
      }
    },
    [refetchClassrooms]
  );

  return {
    classrooms,
    favoriteClassroomIds,
    classroomsLoading,
    classroomsError,
    refetchClassrooms,
    groups,
    groupById,
    groupsLoading,
    groupsError,
    weeklySchedules,
    oneOffSchedules,
    schedulesLoading,
    schedulesError,
    refetchMySchedules,
    classroomNameMap,
    groupDisplayNameMap,
    selectedClassroomForControl,
    setSelectedClassroomForControl,
    selectedGroupForControl,
    setSelectedGroupForControl,
    controlLoading,
    controlError,
    setControlError,
    controlConfirm,
    setControlConfirm,
    activeClassrooms,
    applyControlChange,
    handleTakeControl,
    handleReleaseClass,
  };
}
