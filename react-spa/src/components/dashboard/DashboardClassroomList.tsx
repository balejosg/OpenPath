import React from 'react';
import type {
  ClassroomNavigation,
  ClassroomNavigationKind,
  ClassroomOverviewRow,
} from '../../lib/classroom-overview';
import { getGroupSourceTag } from '../groups/GroupLabel';
import { useOpenPathI18n, type ProductT } from '../../i18n/product-i18n';

type NavigateToClassroom = (
  classroom: { id: string; name: string },
  tab?: 'machines' | 'apps'
) => void;

interface DashboardClassroomListProps {
  rows: readonly ClassroomOverviewRow[];
  hasClassroomData: boolean;
  classroomsFailed: boolean;
  now: number;
  onNavigateToClassroom?: NavigateToClassroom;
}

const COLUMNS =
  'md:grid-cols-[minmax(0,1fr)_minmax(0,1.25fr)_minmax(0,1.25fr)] md:gap-4 md:items-center';

function navigationText(navigation: ClassroomNavigation, t: ProductT): string {
  switch (navigation.kind) {
    case 'manual-unrestricted':
      return `${t('groups.label.unrestricted')} · ${t('groups.source.tag.manual')}`;
    case 'no-group':
      return t('dashboard.overview.list.noGroup');
    case 'disabled-group':
      return t('dashboard.overview.list.disabledGroup', {
        group: navigation.groupName ?? '',
      });
    case 'group':
    case 'unknown-group': {
      if (!navigation.groupName?.trim()) return t('dashboard.overview.list.unknownGroup');
      const tag = getGroupSourceTag(navigation.source, t);
      return tag ? `${navigation.groupName} · ${tag}` : navigation.groupName;
    }
  }
}

function navigationTone(kind: ClassroomNavigationKind): string {
  if (kind === 'no-group' || kind === 'disabled-group') return 'text-red-700 font-medium';
  if (kind === 'manual-unrestricted') return 'text-amber-700 font-medium';
  if (kind === 'unknown-group') return 'text-slate-500';
  return 'text-slate-700';
}

function connectedText(
  row: ClassroomOverviewRow,
  now: number,
  locale: string,
  t: ProductT
): string {
  if (row.machineCount === 0) {
    return t('classrooms.detail.status.noComputers');
  }

  const count = t('dashboard.overview.list.count', {
    online: row.onlineMachineCount,
    total: row.machineCount,
  });
  if (row.onlineMachineCount === 0 && row.lastSeen !== null) {
    const date = new Date(row.lastSeen);
    const sameYear = date.getFullYear() === new Date(now).getFullYear();
    const formatted = new Intl.DateTimeFormat(locale, {
      day: 'numeric',
      month: 'short',
      ...(sameYear ? {} : { year: 'numeric' }),
    }).format(date);
    return `${count} · ${t('dashboard.overview.list.lastSeen', { date: formatted })}`;
  }
  return count;
}

function currentClassText(
  currentClass: NonNullable<ClassroomOverviewRow['currentClass']>,
  now: number,
  locale: string,
  t: ProductT
): string {
  const end = new Date(currentClass.endsAt);
  const time = end.toLocaleTimeString(locale, { timeStyle: 'short' });
  const sameDay = end.toDateString() === new Date(now).toDateString();
  const displayTime = sameDay
    ? time
    : t('dashboard.overview.list.classEndsOtherDay', {
        date: end.toLocaleDateString(locale, { day: 'numeric', month: 'short' }),
        time,
      });

  return currentClass.teacherName
    ? t('dashboard.overview.list.classWithTeacher', {
        teacher: currentClass.teacherName,
        time: displayTime,
      })
    : t('dashboard.overview.list.classWithoutTeacher', { time: displayTime });
}

export function DashboardClassroomList({
  rows,
  hasClassroomData,
  classroomsFailed,
  now,
  onNavigateToClassroom,
}: DashboardClassroomListProps) {
  const { locale, t } = useOpenPathI18n();

  return (
    <section
      aria-labelledby="dashboard-classrooms-title"
      className="bg-white border border-slate-200 rounded-lg p-4 shadow-sm"
    >
      <h2 id="dashboard-classrooms-title" className="text-lg font-semibold text-slate-800">
        {t('dashboard.overview.list.title')}
      </h2>

      {rows.length === 0 ? (
        classroomsFailed && !hasClassroomData ? (
          <p className="mt-3 text-sm text-red-700">{t('dashboard.overview.list.loadError')}</p>
        ) : (
          <div className="mt-3 space-y-1">
            <p className="text-sm text-slate-600">{t('dashboard.classrooms.noneConfigured')}</p>
            <p className="text-sm text-slate-500">{t('dashboard.overview.list.emptyHint')}</p>
          </div>
        )
      ) : (
        <>
          <div
            className={`hidden border-b border-slate-200 px-3 pb-1.5 mt-2 text-xs font-semibold uppercase tracking-wider text-slate-500 md:grid ${COLUMNS}`}
          >
            <span>{t('dashboard.overview.list.classroom')}</span>
            <span>{t('dashboard.overview.list.navigation')}</span>
            <span>{t('dashboard.overview.list.connected')}</span>
          </div>
          <ul className="mt-1 divide-y divide-slate-100">
            {rows.map((row) => {
              const content = (
                <>
                  <span className="min-w-0 text-sm font-medium text-slate-900 [overflow-wrap:anywhere]">
                    {row.name}
                  </span>
                  <span className="min-w-0">
                    <span
                      className={`block text-sm [overflow-wrap:anywhere] ${navigationTone(row.navigation.kind)}`}
                    >
                      {navigationText(row.navigation, t)}
                    </span>
                    {row.currentClass ? (
                      <span className="block text-xs text-slate-500 [overflow-wrap:anywhere]">
                        {currentClassText(row.currentClass, now, locale, t)}
                      </span>
                    ) : null}
                  </span>
                  <span className="min-w-0">
                    <span className="block text-sm text-slate-600 [overflow-wrap:anywhere]">
                      {connectedText(row, now, locale, t)}
                    </span>
                    {row.unverifiedMachineCount > 0 ? (
                      <span className="block text-xs text-slate-500 [overflow-wrap:anywhere]">
                        {t('dashboard.overview.list.unverified', {
                          count: row.unverifiedMachineCount,
                        })}
                      </span>
                    ) : null}
                  </span>
                </>
              );
              const className = `grid grid-cols-1 gap-1 w-full rounded-md px-3 py-2 text-left ${COLUMNS}`;

              return (
                <li key={row.classroomId}>
                  {onNavigateToClassroom ? (
                    <button
                      type="button"
                      data-testid={`dashboard-classroom-${row.classroomId}`}
                      onClick={() => onNavigateToClassroom({ id: row.classroomId, name: row.name })}
                      className={`${className} transition-colors hover:bg-slate-50 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-blue-500 touch:min-h-11`}
                    >
                      {content}
                    </button>
                  ) : (
                    <div
                      data-testid={`dashboard-classroom-${row.classroomId}`}
                      className={className}
                    >
                      {content}
                    </div>
                  )}
                </li>
              );
            })}
          </ul>
        </>
      )}
    </section>
  );
}
