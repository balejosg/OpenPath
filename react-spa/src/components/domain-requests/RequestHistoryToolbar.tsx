import { Trash2 } from 'lucide-react';
import type { RequestHistoryListModel } from '../../hooks/useRequestHistoryList';
import { useT } from '../../i18n/product-i18n';
import { getRequestIds, type HistoryRow } from '../../lib/request-history';
import { Button } from '../ui/Button';

interface RequestHistoryToolbarProps {
  list: Pick<RequestHistoryListModel, 'filteredRows' | 'isFiltered' | 'selection'>;
  onClear: (rows: HistoryRow[]) => void;
}

/** Page selection and the two ways of deleting several rows. */
export function RequestHistoryToolbar({ list, onClear }: RequestHistoryToolbarProps) {
  const t = useT();
  const { filteredRows, isFiltered, selection } = list;
  const filteredCount = getRequestIds(filteredRows).length;

  return (
    <div className="flex flex-wrap items-center justify-between gap-2">
      <div className="flex flex-wrap items-center gap-2">
        <label className="flex min-h-11 items-center gap-2 px-3 text-sm text-slate-600 sm:min-h-0 touch:min-h-11">
          <input
            type="checkbox"
            checked={selection.allPageSelected}
            onChange={selection.togglePage}
            className="rounded border-slate-300"
          />
          <span>{t('domainRequests.history.selection.page')}</span>
        </label>
        {selection.rows.length > 0 ? (
          <>
            <span className="text-sm font-medium text-slate-700" aria-live="polite">
              {t('domainRequests.history.selection.count', { count: selection.rows.length })}
            </span>
            <Button
              variant="outline"
              size="sm"
              className="min-h-11 sm:min-h-0"
              onClick={() => onClear(selection.rows)}
            >
              {t('domainRequests.history.selection.delete')}
            </Button>
            <Button
              variant="ghost"
              size="sm"
              className="min-h-11 sm:min-h-0"
              onClick={selection.clear}
            >
              {t('domainRequests.history.selection.clear')}
            </Button>
          </>
        ) : null}
      </div>
      <Button
        variant="outline"
        size="sm"
        className="min-h-11 text-red-700 sm:min-h-0"
        onClick={() => onClear(filteredRows)}
      >
        <Trash2 size={14} aria-hidden="true" className="mr-1" />
        {!isFiltered
          ? t('domainRequests.history.clear.all')
          : filteredCount === 1
            ? t('domainRequests.history.clear.filteredOne')
            : t('domainRequests.history.clear.filtered', { count: filteredCount })}
      </Button>
    </div>
  );
}
