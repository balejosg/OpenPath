import { AlertTriangle, History, Search } from 'lucide-react';
import {
  useRequestHistoryActions,
  type HistoryNotifier,
} from '../../hooks/useRequestHistoryActions';
import { useRequestHistoryData } from '../../hooks/useRequestHistoryData';
import { useRequestHistoryList } from '../../hooks/useRequestHistoryList';
import { useT } from '../../i18n/product-i18n';
import type { HistoryRow } from '../../lib/request-history';
import { Button } from '../ui/Button';
import { DomainRequestsFilters } from './DomainRequestsFilters';
import { RequestHistoryDialogs } from './RequestHistoryDialogs';
import { RequestHistoryList } from './RequestHistoryList';
import { RequestHistoryToolbar } from './RequestHistoryToolbar';
import { RequestsPagination } from './RequestsPagination';

export interface RulesGroupTarget {
  id: string;
  name: string;
  readOnly?: boolean;
}

interface RequestHistoryPanelProps {
  admin: boolean;
  currentUserId: string | null;
  notify: HistoryNotifier;
  onNavigateToRules?: ((group: RulesGroupTarget) => void) | undefined;
}

export function RequestHistoryPanel({
  admin,
  currentUserId,
  notify,
  onNavigateToRules,
}: RequestHistoryPanelProps) {
  const t = useT();
  const data = useRequestHistoryData();
  const list = useRequestHistoryList({
    requests: data.requests,
    groups: data.groups,
    admin,
    currentUserId,
  });
  const actions = useRequestHistoryActions({
    data,
    rows: list.rows,
    notify,
    onCleared: list.selection.clear,
  });

  const getViewRules = (row: HistoryRow) => {
    const group = list.getGroup(row);
    if (!group || !onNavigateToRules) return undefined;
    return () => onNavigateToRules({ id: group.id, name: group.name });
  };

  if (data.loading) {
    return (
      <div
        role="status"
        aria-label={t('domainRequests.history.loading')}
        className="bg-white border border-slate-200 rounded-lg p-8 shadow-sm flex justify-center"
      >
        <div className="animate-spin rounded-full h-8 w-8 border-b-2 border-blue-600"></div>
      </div>
    );
  }

  // A failed background refetch keeps what was already on screen.
  if (data.failed && data.requests.length === 0) {
    return (
      <div className="bg-red-50 border border-red-200 rounded-lg p-4 flex flex-wrap items-center gap-3">
        <AlertTriangle className="text-red-500" size={20} />
        <span className="text-red-700">{t('domainRequests.history.error.load')}</span>
        <Button variant="outline" size="sm" className="min-h-11 sm:min-h-0" onClick={data.retry}>
          {t('domainRequests.history.retry')}
        </Button>
      </div>
    );
  }

  return (
    <div className="space-y-4">
      {list.rows.length === 0 ? (
        <div className="flex flex-col items-center justify-center rounded-lg border border-slate-200 bg-white p-8 text-center shadow-sm">
          <History size={32} className="mb-3 text-slate-300" />
          <h2 className="text-lg font-semibold text-slate-800">
            {t('domainRequests.history.empty.title')}
          </h2>
          <p className="mt-1 text-sm text-slate-500">{t('domainRequests.history.empty.body')}</p>
        </div>
      ) : (
        <>
          <DomainRequestsFilters {...list.filters} admin={admin} />

          {list.filteredRows.length === 0 ? (
            <div className="bg-white border border-slate-200 rounded-lg p-8 shadow-sm text-center">
              <Search size={32} className="mx-auto text-slate-300 mb-3" />
              <p className="text-slate-500">{t('domainRequests.history.noResults')}</p>
              <Button
                variant="outline"
                size="sm"
                className="mt-4 min-h-11 sm:min-h-0"
                onClick={list.clearFilters}
              >
                {t('domainRequests.table.clearFilters')}
              </Button>
            </div>
          ) : (
            <>
              <RequestHistoryToolbar list={list} onClear={actions.openClear} />
              <RequestHistoryList
                rows={list.pageRows}
                getGroupName={list.getGroupName}
                isSelected={list.selection.isSelected}
                onToggle={list.selection.toggle}
                actions={actions}
                getViewRules={getViewRules}
              />
              <RequestsPagination pagination={list.pagination} />
            </>
          )}
        </>
      )}

      <RequestHistoryDialogs
        actions={actions}
        getGroupName={(groupId) =>
          data.groups.find((group) => group.path === groupId)?.name ?? groupId
        }
      />
    </div>
  );
}
