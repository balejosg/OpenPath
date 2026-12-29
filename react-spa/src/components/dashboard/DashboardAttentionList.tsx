import React from 'react';
import type { ClassroomOverviewNotice } from '../../lib/classroom-overview';
import { machineProtectionReasonKey } from '../../lib/machine-protection';
import { useOpenPathI18n } from '../../i18n/product-i18n';
import { Button } from '../ui/Button';

type NavigateToClassroom = (
  classroom: { id: string; name: string },
  tab?: 'machines' | 'apps'
) => void;
type NavigateToDomainRequests = (options?: { scope: 'all' }) => void;

interface DashboardAttentionListProps {
  notices: readonly ClassroomOverviewNotice[];
  onNavigateToClassroom?: NavigateToClassroom;
  onNavigateToDomainRequests?: NavigateToDomainRequests;
}

function severityClasses(kind: ClassroomOverviewNotice['kind']): {
  container: string;
  dot: string;
} {
  if (kind === 'no-group' || kind === 'disabled-group' || kind === 'unprotected-machines') {
    return { container: 'border-red-200 bg-red-50', dot: 'bg-red-500' };
  }
  if (kind === 'absent-machines') {
    return { container: 'border-amber-200 bg-amber-50', dot: 'bg-amber-500' };
  }
  return { container: 'border-blue-200 bg-blue-50', dot: 'bg-blue-500' };
}

export function DashboardAttentionList({
  notices,
  onNavigateToClassroom,
  onNavigateToDomainRequests,
}: DashboardAttentionListProps) {
  const { t } = useOpenPathI18n();

  if (notices.length === 0) return null;

  return (
    <section
      aria-labelledby="dashboard-attention-title"
      className="bg-white border border-slate-200 rounded-lg p-4 shadow-sm"
    >
      <h2
        id="dashboard-attention-title"
        className="text-sm font-semibold uppercase tracking-wider text-slate-500"
      >
        {t('dashboard.overview.attention.title')}
      </h2>
      <ul className="mt-2 space-y-1.5">
        {notices.map((notice, index) => {
          const severity = severityClasses(notice.kind);
          const classroomName = 'classroomName' in notice ? notice.classroomName : null;

          let text: string;
          let actionLabel: string | null = null;
          let onAction: (() => void) | null = null;
          let namesText: string | null = null;

          if (notice.kind === 'no-group') {
            text = t('dashboard.overview.attention.noGroup');
            if (onNavigateToClassroom) {
              actionLabel = t('dashboard.overview.action.openClassroom');
              onAction = () =>
                onNavigateToClassroom({ id: notice.classroomId, name: notice.classroomName });
            }
          } else if (notice.kind === 'disabled-group') {
            text = t('dashboard.overview.attention.disabledGroup', { group: notice.groupName });
            if (onNavigateToClassroom) {
              actionLabel = t('dashboard.overview.action.openClassroom');
              onAction = () =>
                onNavigateToClassroom({ id: notice.classroomId, name: notice.classroomName });
            }
          } else if (notice.kind === 'unprotected-machines') {
            const reason = t(machineProtectionReasonKey(notice.reason));
            const reasonText = notice.otherReasons
              ? t('dashboard.overview.attention.otherReasons', { reason })
              : reason;
            text =
              notice.count === 1
                ? t('dashboard.overview.attention.unprotectedSingular', { reason: reasonText })
                : t('dashboard.overview.attention.unprotectedPlural', {
                    count: notice.count,
                    reason: reasonText,
                  });
            if (notice.machineNames.length > 0) {
              const more = notice.count - notice.machineNames.length;
              namesText =
                more > 0
                  ? t('dashboard.overview.attention.namesMore', {
                      names: notice.machineNames.join(', '),
                      count: more,
                    })
                  : notice.machineNames.join(', ');
            }
            if (onNavigateToClassroom) {
              actionLabel = t('dashboard.overview.action.viewComputers');
              onAction = () =>
                onNavigateToClassroom(
                  { id: notice.classroomId, name: notice.classroomName },
                  'machines'
                );
            }
          } else if (notice.kind === 'absent-machines') {
            text =
              notice.count === 1
                ? t('dashboard.overview.attention.absentSingular', { count: notice.count })
                : t('dashboard.overview.attention.absentPlural', { count: notice.count });
            if (notice.machineNames.length > 0) {
              const more = notice.count - notice.machineNames.length;
              namesText =
                more > 0
                  ? t('dashboard.overview.attention.namesMore', {
                      names: notice.machineNames.join(', '),
                      count: more,
                    })
                  : notice.machineNames.join(', ');
            }
            if (onNavigateToClassroom) {
              actionLabel = t('dashboard.overview.action.viewComputers');
              onAction = () =>
                onNavigateToClassroom(
                  { id: notice.classroomId, name: notice.classroomName },
                  'machines'
                );
            }
          } else if (notice.kind === 'app-requests') {
            text =
              notice.count === 1
                ? t('dashboard.overview.attention.appsSingular', { count: notice.count })
                : t('dashboard.overview.attention.appsPlural', { count: notice.count });
            if (onNavigateToClassroom) {
              actionLabel = t('dashboard.overview.action.review');
              onAction = () =>
                onNavigateToClassroom(
                  { id: notice.classroomId, name: notice.classroomName },
                  'apps'
                );
            }
          } else {
            text =
              notice.count === 1
                ? t('dashboard.overview.attention.pagesSingular', { count: notice.count })
                : t('dashboard.overview.attention.pagesPlural', { count: notice.count });
            if (onNavigateToDomainRequests) {
              actionLabel = t('dashboard.overview.action.review');
              onAction = () => onNavigateToDomainRequests({ scope: 'all' });
            }
          }

          const accessibleActionName =
            actionLabel !== null
              ? t('dashboard.overview.action.label', {
                  action: actionLabel,
                  target:
                    notice.kind === 'page-requests'
                      ? t('dashboard.overview.source.pageRequests')
                      : (classroomName ?? ''),
                })
              : null;

          return (
            <li
              key={
                notice.kind === 'page-requests'
                  ? 'page-requests'
                  : `${notice.kind}-${notice.classroomId}-${String(index)}`
              }
              className={`flex flex-col gap-2 rounded-md border px-3 py-1.5 sm:flex-row sm:items-start sm:justify-between sm:gap-3 ${severity.container}`}
            >
              <div className="flex min-w-0 items-start gap-2 sm:flex-1">
                <span
                  aria-hidden="true"
                  className={`mt-1.5 h-2 w-2 shrink-0 rounded-full ${severity.dot}`}
                />
                <div className="min-w-0 space-y-1">
                  <p className="text-sm text-slate-800 [overflow-wrap:anywhere]">
                    {classroomName ? (
                      <span className="font-medium text-slate-900">{classroomName} · </span>
                    ) : null}
                    <span>{text}</span>
                  </p>
                  {namesText ? (
                    <p className="text-xs text-slate-600 [overflow-wrap:anywhere]">{namesText}</p>
                  ) : null}
                </div>
              </div>
              {accessibleActionName !== null && onAction !== null ? (
                <Button
                  type="button"
                  size="sm"
                  variant="outline"
                  aria-label={accessibleActionName}
                  onClick={onAction}
                  className="shrink-0 self-start bg-white sm:self-auto"
                >
                  {actionLabel}
                </Button>
              ) : null}
            </li>
          );
        })}
      </ul>
    </section>
  );
}
