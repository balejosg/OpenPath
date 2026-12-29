import React from 'react';
import { Loader2 } from 'lucide-react';
import type { ClassroomOverview } from '../../lib/classroom-overview';
import type { DashboardSourceId } from '../../hooks/useDashboardViewModel';
import { useOpenPathI18n, type ProductI18nKey } from '../../i18n/product-i18n';
import { Button } from '../ui/Button';

const SOURCE_LABELS: readonly (readonly [DashboardSourceId, ProductI18nKey])[] = [
  ['classrooms', 'dashboard.overview.source.classrooms'],
  ['groups', 'dashboard.overview.source.groups'],
  ['pageRequests', 'dashboard.overview.source.pageRequests'],
  ['appRequests', 'dashboard.overview.source.appRequests'],
];

interface DashboardStatusHeaderProps {
  loading: boolean;
  overview: ClassroomOverview;
  failedSources: readonly DashboardSourceId[];
  complete: boolean;
  lastChecked: number | null;
  onRetry: () => void;
}

export function DashboardStatusHeader({
  loading,
  overview,
  failedSources,
  complete,
  lastChecked,
  onRetry,
}: DashboardStatusHeaderProps) {
  const { locale, t } = useOpenPathI18n();
  const noticeCount = overview.notices.length;

  let title: string;
  if (loading) {
    title = t('dashboard.status.checking');
  } else if (noticeCount > 0) {
    title =
      noticeCount === 1
        ? t('dashboard.overview.noticesSingular', { count: noticeCount })
        : t('dashboard.overview.noticesPlural', { count: noticeCount });
  } else if (complete) {
    title = t('dashboard.overview.noNotices');
  } else {
    title = t('dashboard.overview.incomplete');
  }

  const missing: string[] = [];
  if (!loading) {
    for (const [source, key] of SOURCE_LABELS) {
      if (failedSources.includes(source)) missing.push(t(key));
    }
    if (overview.unverifiedGroupCount > 0) {
      missing.push(
        overview.unverifiedGroupCount === 1
          ? t('dashboard.overview.missing.groupsSingular', {
              count: overview.unverifiedGroupCount,
            })
          : t('dashboard.overview.missing.groupsPlural', {
              count: overview.unverifiedGroupCount,
            })
      );
    }
    if (overview.orphanAppRequestCount > 0) {
      missing.push(t('dashboard.overview.missing.orphanApps'));
    }
  }
  const missingText =
    missing.length > 0 ? t('dashboard.overview.missing', { items: missing.join(', ') }) : null;

  const manualFreeText =
    overview.manualUnrestrictedCount === 1
      ? t('dashboard.overview.manualFreeSingular')
      : t('dashboard.overview.manualFreePlural', { count: overview.manualUnrestrictedCount });

  return (
    <section className="bg-white border border-slate-200 rounded-lg p-4 shadow-sm">
      <div role="status">
        <h2
          data-testid="dashboard-system-status"
          className="text-xl font-semibold text-slate-800 flex items-center gap-2"
        >
          {loading ? (
            <Loader2 size={20} className="animate-spin text-slate-400" aria-hidden="true" />
          ) : null}
          <span>{title}</span>
        </h2>
      </div>

      {!loading && (
        <div className="mt-2 space-y-2 text-sm text-slate-600">
          {overview.protection !== null ? (
            <p data-testid="dashboard-protection">
              {t('dashboard.overview.protection', {
                checked: overview.protection.checked,
                online: overview.protection.online,
              })}
            </p>
          ) : null}

          {!complete && noticeCount > 0 ? <p>{t('dashboard.overview.incomplete')}</p> : null}

          {!complete && missingText ? <p>{missingText}</p> : null}

          {noticeCount === 0 && complete ? (
            <>
              <p>{t('dashboard.overview.scope')}</p>
              {overview.manualUnrestrictedCount > 0 ? <p>{manualFreeText}</p> : null}
            </>
          ) : null}

          {!complete ? (
            <div>
              <Button type="button" size="sm" variant="outline" onClick={onRetry}>
                {t('dashboard.overview.retry')}
              </Button>
            </div>
          ) : null}

          {lastChecked !== null ? (
            <span data-testid="dashboard-last-check" className="block">
              {t('dashboard.status.lastCheck', {
                time: new Date(lastChecked).toLocaleTimeString(locale),
              })}
            </span>
          ) : null}
        </div>
      )}
    </section>
  );
}
