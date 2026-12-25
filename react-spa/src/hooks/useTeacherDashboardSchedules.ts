import { useQuery } from '@tanstack/react-query';

import type { ClassroomListModel } from '../lib/classrooms';
import { useT } from '../i18n/product-i18n';
import { trpc } from '../lib/trpc';
import type { OneOffScheduleWithPermissions, ScheduleWithPermissions } from '../types';

export interface TeacherDashboardSchedulesResult {
  weeklySchedules: ScheduleWithPermissions[];
  oneOffSchedules: OneOffScheduleWithPermissions[];
  loading: boolean;
  error: string | null;
  refetchSchedules: () => Promise<void>;
}

export function useTeacherDashboardSchedules(
  classrooms: readonly ClassroomListModel[]
): TeacherDashboardSchedulesResult {
  const t = useT();
  const hasClassrooms = classrooms.length > 0;
  const visibleClassroomIds = new Set(classrooms.map((classroom) => classroom.id));

  const query = useQuery({
    queryKey: ['teacher-dashboard', 'my-schedules'],
    queryFn: () => trpc.schedules.listMine.query(),
    enabled: hasClassrooms,
    staleTime: 30_000,
  });

  const weeklySchedules = hasClassrooms
    ? (query.data?.schedules ?? []).filter(
        (schedule) => schedule.isMine && visibleClassroomIds.has(schedule.classroomId)
      )
    : [];
  const oneOffSchedules = hasClassrooms
    ? (query.data?.oneOffSchedules ?? []).filter(
        (schedule) => schedule.isMine && visibleClassroomIds.has(schedule.classroomId)
      )
    : [];

  const loading = hasClassrooms && query.isPending;
  const error = hasClassrooms && query.error ? t('teacherDashboard.error.loadSchedules') : null;

  async function refetchSchedules(): Promise<void> {
    if (!hasClassrooms) return;
    await query.refetch();
  }

  return {
    weeklySchedules,
    oneOffSchedules,
    loading,
    error,
    refetchSchedules,
  };
}
