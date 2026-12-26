import { CheckCircle, Clock, Trash2, XCircle } from 'lucide-react';
import type { DomainRequestsTableModel } from '../../hooks/useDomainRequestsViewModel';
import { useT } from '../../i18n/product-i18n';
import { getRequestDisplayName } from '../../lib/local-access-request';

interface DomainRequestsCardsProps {
  model: DomainRequestsTableModel;
}

/** Phone layout of the unblock requests: one card per request, no horizontal scrolling. */
export function DomainRequestsCards({ model }: DomainRequestsCardsProps) {
  const t = useT();

  return (
    <div data-testid="domain-requests-mobile" className="space-y-3 md:hidden">
      {model.bulkSelection.canSelectPage && (
        <label className="flex min-h-11 items-center gap-3 px-1 text-sm text-slate-600">
          <input
            type="checkbox"
            checked={model.bulkSelection.allPagePendingSelected}
            onChange={model.bulkSelection.onToggleSelectPage}
            className="h-5 w-5 rounded border-slate-300"
          />
          {t('domainRequests.table.bulkSelectPage')}
        </label>
      )}

      <ul className="space-y-3">
        {model.rows.map((request) => {
          const displayName = getRequestDisplayName(request.domain, t);
          return (
            <li
              key={request.id}
              data-testid="request-card"
              data-status={request.status}
              className="rounded-lg border border-slate-200 bg-white p-4 shadow-sm"
            >
              <div className="flex items-start gap-3">
                {request.selectable && (
                  <label className="flex shrink-0 touch:-m-3 touch:cursor-pointer touch:p-3">
                    <input
                      type="checkbox"
                      checked={request.selected}
                      onChange={() => model.bulkSelection.onToggleRequest(request.id)}
                      className="mt-0.5 h-5 w-5 rounded border-slate-300"
                      aria-label={t('domainRequests.table.selectDomain', { domain: displayName })}
                    />
                  </label>
                )}
                <p className="min-w-0 flex-1 break-words font-medium text-slate-800">
                  {displayName}
                </p>
                <span
                  className={`shrink-0 rounded-full border px-2 py-0.5 text-xs font-medium ${request.statusClassName}`}
                >
                  {request.statusLabel}
                </span>
              </div>

              <div className="mt-2 space-y-1 break-words text-sm">
                {request.reason && <p className="text-slate-600">{request.reason}</p>}
                {request.blockCauseLabel && (
                  <p className="text-xs text-amber-700">{request.blockCauseLabel}</p>
                )}
                <p className="text-xs text-slate-400">{request.sourceSummary}</p>
              </div>

              <dl className="mt-3 grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 text-sm">
                <dt className="text-slate-500">{t('domainRequests.table.machine')}</dt>
                <dd className="min-w-0 break-words text-slate-700">{request.machineHostname}</dd>
                <dt className="text-slate-500">{t('domainRequests.table.group')}</dt>
                <dd className="min-w-0 break-words text-slate-700">
                  {request.groupName}
                  {model.showGroupOwnership && (
                    <span className="block text-xs text-slate-500">
                      {request.isOwnGroup
                        ? t('domainRequests.table.yourGroup')
                        : (request.groupOwnerName ?? t('groups.grid.ownerUnassigned'))}
                    </span>
                  )}
                </dd>
                <dt className="text-slate-500">{t('domainRequests.table.date')}</dt>
                <dd className="flex items-center gap-1 text-slate-700">
                  <Clock size={14} className="shrink-0 text-slate-400" />
                  {request.formattedCreatedAt}
                </dd>
              </dl>

              {(request.reviewable || model.canDeleteRequests) && (
                <div className="mt-4 flex gap-2">
                  {request.reviewable && (
                    <>
                      <button
                        type="button"
                        onClick={() => model.onOpenApprove(request.id)}
                        className="inline-flex min-h-11 flex-1 items-center justify-center gap-2 rounded-lg bg-green-600 px-3 text-sm font-medium text-white hover:bg-green-700"
                      >
                        <CheckCircle size={18} />
                        {t('domainRequests.table.approve')}
                      </button>
                      <button
                        type="button"
                        onClick={() => model.onOpenReject(request.id)}
                        className="inline-flex min-h-11 flex-1 items-center justify-center gap-2 rounded-lg border border-red-200 px-3 text-sm font-medium text-red-700 hover:bg-red-50"
                      >
                        <XCircle size={18} />
                        {t('domainRequests.table.reject')}
                      </button>
                    </>
                  )}
                  {model.canDeleteRequests && (
                    <button
                      type="button"
                      onClick={() => model.onOpenDelete(request.id)}
                      aria-label={t('domainRequests.table.delete')}
                      className="ml-auto inline-flex h-11 w-11 shrink-0 items-center justify-center rounded-lg text-slate-500 hover:bg-red-50 hover:text-red-600"
                    >
                      <Trash2 size={18} />
                    </button>
                  )}
                </div>
              )}
            </li>
          );
        })}
      </ul>
    </div>
  );
}
