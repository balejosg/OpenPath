import { CheckCircle, CheckCircle2, Clock, Monitor, Search, Trash2, XCircle } from 'lucide-react';
import type { DomainRequestsTableModel } from '../../hooks/useDomainRequestsViewModel';
import { useT } from '../../i18n/product-i18n';
import { getRequestDisplayName } from '../../lib/local-access-request';
import { DomainRequestsCards } from './DomainRequestsCards';
import { RequestsPagination } from './RequestsPagination';

/** A line under the domain: cut with a mouse, where the title shows it whole, and wrapped on touch. */
const DETAIL_CLASS =
  'text-xs mt-0.5 truncate max-w-xs touch:whitespace-normal touch:[overflow-wrap:anywhere]';

interface DomainRequestsTableProps {
  model: DomainRequestsTableModel;
}

export function DomainRequestsTable({ model }: DomainRequestsTableProps) {
  const t = useT();

  if (model.emptyState === 'no-requests') {
    return (
      <div className="flex flex-col items-center justify-center h-[50vh] bg-white rounded-lg border border-slate-200 shadow-sm text-slate-500">
        <div className="bg-green-50 p-4 rounded-full mb-4">
          <CheckCircle2 size={48} className="text-green-500" />
        </div>
        <h2 className="text-xl font-semibold text-slate-800">
          {t('domainRequests.table.emptyTitle')}
        </h2>
        <p className="mt-2 text-slate-500 text-sm">{t('domainRequests.table.emptyBody')}</p>
      </div>
    );
  }

  if (model.emptyState === 'no-filter-results') {
    return (
      <div className="bg-white border border-slate-200 rounded-lg p-8 shadow-sm text-center">
        <Search size={32} className="mx-auto text-slate-300 mb-3" />
        <p className="text-slate-500">{t('domainRequests.table.noFilterResults')}</p>
        <button
          type="button"
          onClick={model.onClearFilters}
          className="mt-4 px-3 py-2 text-sm bg-white border border-slate-300 rounded-lg text-slate-700 hover:bg-slate-50"
        >
          {t('domainRequests.table.clearFilters')}
        </button>
      </div>
    );
  }

  return (
    <>
      <DomainRequestsCards model={model} />

      <div
        data-testid="domain-requests-desktop"
        className="hidden md:block bg-white border border-slate-200 rounded-lg shadow-sm overflow-hidden"
      >
        <div className="@container overflow-x-auto">
          <table className="w-full">
            <thead className="bg-slate-50 border-b border-slate-200">
              <tr>
                <th className="text-left px-4 py-3">
                  <label className="touch:-m-3 touch:inline-block touch:cursor-pointer touch:p-3">
                    <input
                      type="checkbox"
                      checked={model.bulkSelection.allPagePendingSelected}
                      onChange={model.bulkSelection.onToggleSelectPage}
                      disabled={!model.bulkSelection.canSelectPage}
                      className="rounded border-slate-300"
                      title={model.bulkSelection.title}
                      aria-label={t('domainRequests.table.bulkSelectPage')}
                    />
                  </label>
                </th>
                <th className="text-left px-4 py-3 text-xs font-semibold text-slate-600 uppercase tracking-wider">
                  {t('domainRequests.table.domain')}
                </th>
                <th className="text-left px-4 py-3 text-xs font-semibold text-slate-600 uppercase tracking-wider @max-4xl:hidden">
                  {t('domainRequests.table.machine')}
                </th>
                <th className="text-left px-4 py-3 text-xs font-semibold text-slate-600 uppercase tracking-wider">
                  {t('domainRequests.table.group')}
                </th>
                <th className="text-left px-4 py-3 text-xs font-semibold text-slate-600 uppercase tracking-wider">
                  {t('domainRequests.table.status')}
                </th>
                <th className="text-left px-4 py-3 text-xs font-semibold text-slate-600 uppercase tracking-wider @max-4xl:hidden">
                  {t('domainRequests.table.date')}
                </th>
                <th className="text-right px-4 py-3 text-xs font-semibold text-slate-600 uppercase tracking-wider">
                  {t('domainRequests.table.actions')}
                </th>
              </tr>
            </thead>
            <tbody className="divide-y divide-slate-200">
              {model.rows.map((request) => (
                <tr
                  key={request.id}
                  data-testid="request-row"
                  data-status={request.status}
                  className="hover:bg-slate-50 transition-colors"
                >
                  <td className="px-4 py-3">
                    {request.selectable ? (
                      <label className="touch:-m-3 touch:inline-block touch:cursor-pointer touch:p-3">
                        <input
                          type="checkbox"
                          checked={request.selected}
                          onChange={() => model.bulkSelection.onToggleRequest(request.id)}
                          className="rounded border-slate-300"
                          aria-label={t('domainRequests.table.selectDomain', {
                            domain: getRequestDisplayName(request.domain, t),
                          })}
                        />
                      </label>
                    ) : null}
                  </td>
                  <td className="px-4 py-3">
                    <div>
                      <div
                        data-testid="domain-name"
                        className="font-medium text-slate-800 [overflow-wrap:anywhere]"
                      >
                        {getRequestDisplayName(request.domain, t)}
                      </div>
                      {request.reason && (
                        <div className={`text-slate-500 ${DETAIL_CLASS}`} title={request.reason}>
                          {request.reason}
                        </div>
                      )}
                      {request.blockCauseLabel ? (
                        <div
                          data-testid="block-cause"
                          className={`text-amber-700 ${DETAIL_CLASS}`}
                          title={request.blockCauseLabel}
                        >
                          {request.blockCauseLabel}
                        </div>
                      ) : null}
                      <div
                        className={`text-slate-400 ${DETAIL_CLASS}`}
                        title={request.sourceSummary}
                      >
                        {request.sourceSummary}
                      </div>
                      <dl className="mt-1 space-y-0.5 text-sm text-slate-600 @4xl:hidden">
                        <div className="flex items-start gap-1">
                          <dt className="shrink-0">
                            <Monitor size={14} aria-hidden="true" className="mt-0.5" />
                            <span className="sr-only">{t('domainRequests.table.machine')}</span>
                          </dt>
                          <dd className="min-w-0 [overflow-wrap:anywhere]">
                            {request.machineHostname}
                          </dd>
                        </div>
                        <div className="flex items-start gap-1 text-slate-500">
                          <dt className="shrink-0">
                            <Clock size={14} aria-hidden="true" className="mt-0.5" />
                            <span className="sr-only">{t('domainRequests.table.date')}</span>
                          </dt>
                          <dd>{request.formattedCreatedAt}</dd>
                        </div>
                      </dl>
                    </div>
                  </td>
                  <td className="px-4 py-3 text-sm text-slate-600 [overflow-wrap:anywhere] @max-4xl:hidden">
                    {request.machineHostname}
                  </td>
                  <td className="px-4 py-3 text-sm text-slate-600">
                    <div className="flex flex-wrap items-center gap-1.5">
                      <span className="[overflow-wrap:anywhere]">{request.groupName}</span>
                      {model.showGroupOwnership && request.isOwnGroup && (
                        <span className="text-xs px-2 py-0.5 rounded-full border font-medium border-blue-200 bg-blue-50 text-blue-700">
                          {t('domainRequests.table.yourGroup')}
                        </span>
                      )}
                    </div>
                    {model.showGroupOwnership && !request.isOwnGroup && (
                      <div className="text-xs text-slate-400 mt-0.5">
                        {request.groupOwnerName ?? t('groups.grid.ownerUnassigned')}
                      </div>
                    )}
                  </td>
                  <td className="px-4 py-3">
                    <span
                      className={`text-xs px-2 py-0.5 rounded-full border font-medium ${request.statusClassName}`}
                    >
                      {request.statusLabel}
                    </span>
                  </td>
                  <td className="px-4 py-3 text-sm text-slate-500 @max-4xl:hidden">
                    <div className="flex items-center gap-1">
                      <Clock size={14} />
                      {request.formattedCreatedAt}
                    </div>
                  </td>
                  <td className="px-4 py-3">
                    <div className="flex items-center justify-end gap-2">
                      {request.reviewable && (
                        <>
                          <button
                            onClick={() => model.onOpenApprove(request.id)}
                            className="p-1.5 text-green-600 hover:bg-green-50 rounded-lg transition-colors"
                            title={t('domainRequests.table.approve')}
                          >
                            <CheckCircle size={18} />
                          </button>
                          <button
                            onClick={() => model.onOpenReject(request.id)}
                            className="p-1.5 text-red-600 hover:bg-red-50 rounded-lg transition-colors"
                            title={t('domainRequests.table.reject')}
                          >
                            <XCircle size={18} />
                          </button>
                        </>
                      )}
                      {model.canDeleteRequests ? (
                        <button
                          onClick={() => model.onOpenDelete(request.id)}
                          className="p-1.5 text-slate-400 hover:text-red-600 hover:bg-red-50 rounded-lg transition-colors"
                          title={t('domainRequests.table.delete')}
                        >
                          <Trash2 size={18} />
                        </button>
                      ) : null}
                    </div>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </div>

      <RequestsPagination pagination={model.pagination} />
    </>
  );
}
