import { useT } from '../../i18n/product-i18n';

interface RequestsPaginationProps {
  pagination: {
    currentPage: number;
    totalPages: number;
    totalItems: number;
    visibleStart: number;
    visibleEnd: number;
    onChangePage: (updater: (page: number) => number) => void;
  };
}

const BUTTON_CLASS =
  'min-h-11 px-3 py-1 border border-slate-300 rounded disabled:opacity-50 sm:min-h-0';

export function RequestsPagination({ pagination }: RequestsPaginationProps) {
  const t = useT();
  if (pagination.totalItems === 0) return null;

  return (
    <div className="flex flex-wrap items-center justify-between gap-2 text-sm text-slate-600">
      <span>
        {t('domainRequests.pagination.showing', {
          start: pagination.visibleStart,
          end: pagination.visibleEnd,
          total: pagination.totalItems,
        })}
      </span>
      <div className="flex items-center gap-2">
        <button
          type="button"
          onClick={() => pagination.onChangePage((page) => Math.max(1, page - 1))}
          disabled={pagination.currentPage <= 1}
          className={BUTTON_CLASS}
        >
          {t('common.previous')}
        </button>
        <span>
          {t('domainRequests.pagination.page', {
            current: pagination.currentPage,
            total: pagination.totalPages,
          })}
        </span>
        <button
          type="button"
          onClick={() =>
            pagination.onChangePage((page) => Math.min(pagination.totalPages, page + 1))
          }
          disabled={pagination.currentPage >= pagination.totalPages}
          className={BUTTON_CLASS}
        >
          {t('common.next')}
        </button>
      </div>
    </div>
  );
}
