import React from 'react';
import { Calendar, Folder, Loader2 } from 'lucide-react';
import type { useTeacherDashboardViewModel } from '../../hooks/useTeacherDashboardViewModel';
import { useT } from '../../i18n/product-i18n';
import { GroupLabel } from '../groups/GroupLabel';

type TeacherDashboardViewModel = ReturnType<typeof useTeacherDashboardViewModel>;

interface TeacherActiveClassroomsCardProps {
  viewModel: TeacherDashboardViewModel;
}

export const TeacherActiveClassroomsCard: React.FC<TeacherActiveClassroomsCardProps> = ({
  viewModel,
}) => {
  const t = useT();
  const {
    classroomsLoading,
    activeClassrooms,
    groupById,
    handleReleaseClass,
    releasingClassroomId,
    releaseError,
  } = viewModel;

  return (
    <div className="bg-white border border-slate-200 rounded-lg p-6 shadow-sm flex flex-col">
      <h3 className="text-lg font-semibold text-slate-800 mb-4 flex items-center gap-2">
        <Calendar className="text-indigo-500" size={20} />
        {t('teacher.activeClassrooms.title')}
      </h3>

      {releaseError ? (
        <p role="alert" className="mb-3 text-xs text-red-600">
          {releaseError}
        </p>
      ) : null}

      <div className="flex-1 overflow-y-auto pr-2 custom-scrollbar space-y-3">
        {classroomsLoading ? (
          <div className="flex items-center justify-center py-8">
            <Loader2 className="w-6 h-6 animate-spin text-slate-400" />
          </div>
        ) : activeClassrooms.length === 0 ? (
          <div className="text-center py-8">
            <Folder className="w-10 h-10 text-slate-300 mx-auto mb-3" />
            <p className="text-slate-500 text-sm">{t('teacher.activeClassrooms.empty')}</p>
          </div>
        ) : (
          <div className="grid grid-cols-1 gap-3 md:grid-cols-2">
            {activeClassrooms.map((c) => {
              const isReleasing = releasingClassroomId === c.classroomId;
              return (
                <div
                  key={c.classroomId}
                  className="border border-slate-200 rounded-lg p-4 bg-slate-50 flex items-center justify-between gap-3"
                >
                  <div className="min-w-0">
                    <h4
                      className="font-semibold text-slate-800 text-sm truncate touch:whitespace-normal touch:[overflow-wrap:anywhere]"
                      title={c.classroomName}
                    >
                      {c.classroomName}
                    </h4>
                    <p className="text-xs text-slate-500 mt-1">
                      {t('teacher.activeClassrooms.using')}{' '}
                      <GroupLabel
                        variant="text"
                        className="font-medium text-slate-700"
                        groupId={c.groupId}
                        group={c.group}
                        source={c.source}
                      />
                    </p>
                  </div>
                  {c.hasManualOverride &&
                    c.source === 'manual' &&
                    (c.unrestricted || groupById.has(c.groupId)) && (
                      <button
                        type="button"
                        disabled={isReleasing}
                        onClick={() => void handleReleaseClass(c.classroomId)}
                        className="shrink-0 inline-flex items-center gap-1.5 text-xs bg-white border border-slate-300 hover:bg-slate-100 text-slate-700 px-3 py-1.5 rounded-lg transition-colors font-medium shadow-sm disabled:opacity-50 touch:min-h-11"
                      >
                        {isReleasing ? <Loader2 size={12} className="animate-spin" /> : null}
                        {t('teacher.activeClassrooms.endClass')}
                      </button>
                    )}
                </div>
              );
            })}
          </div>
        )}
      </div>
    </div>
  );
};
