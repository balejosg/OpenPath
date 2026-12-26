import type { DomainRequest } from '@openpath/api';
import type { RequestAccess } from '@openpath/shared/schemas';
import { Ban, CheckCircle2, CircleSlash, Clock } from 'lucide-react';
import type { RequestHistoryActions } from '../../hooks/useRequestHistoryActions';
import { useOpenPathI18n, type ProductT } from '../../i18n/product-i18n';
import { getRequestDisplayName } from '../../lib/local-access-request';
import { formatMachineName } from '../../lib/machine-name';
import { getAccessLabel, getDecisionDate, type HistoryRow } from '../../lib/request-history';
import { Button } from '../ui/Button';
import { RowMenu, type RowMenuItem } from '../ui/RowMenu';

interface RequestHistoryListProps {
  rows: HistoryRow[];
  getGroupName: (row: HistoryRow) => string;
  isSelected: (row: HistoryRow) => boolean;
  onToggle: (row: HistoryRow) => void;
  actions: Pick<
    RequestHistoryActions,
    'busyKey' | 'openAllow' | 'openRevoke' | 'openDuration' | 'openClear'
  >;
  /** Undefined when the row's group cannot be opened. */
  getViewRules: (row: HistoryRow) => (() => void) | undefined;
}

function formatDecisionDate(value: string, locale: string): string {
  const date = new Date(value);
  return date.toLocaleDateString(locale, {
    day: 'numeric',
    month: 'short',
    ...(date.getFullYear() === new Date().getFullYear() ? {} : { year: 'numeric' }),
  });
}

function getDecisionLabel({ status, resolvedBy }: DomainRequest, t: ProductT): string {
  if (status === 'approved') {
    return resolvedBy
      ? t('domainRequests.history.approvedBy', { name: resolvedBy })
      : t('domainRequests.history.approved');
  }
  return resolvedBy
    ? t('domainRequests.history.rejectedBy', { name: resolvedBy })
    : t('domainRequests.history.rejected');
}

function AccessBadge({ access, label }: { access: RequestAccess; label: string }) {
  const temporary = access.untilClassEnds || access.expiresAt !== null;
  const [Icon, color] =
    access.state === 'allowed'
      ? temporary
        ? [Clock, 'border-blue-200 bg-blue-50 text-blue-800']
        : [CheckCircle2, 'border-green-200 bg-green-50 text-green-800']
      : access.state === 'blocked'
        ? [Ban, 'border-red-200 bg-red-50 text-red-800']
        : [CircleSlash, 'border-slate-200 bg-slate-50 text-slate-600'];

  return (
    <span
      data-testid="history-access"
      className={`inline-flex min-w-0 items-center gap-1 rounded-full border px-2 py-0.5 text-xs font-medium ${color}`}
    >
      <Icon size={12} aria-hidden="true" className="shrink-0" />
      <span className="break-all">{label}</span>
    </span>
  );
}

export function RequestHistoryList({
  rows,
  getGroupName,
  isSelected,
  onToggle,
  actions,
  getViewRules,
}: RequestHistoryListProps) {
  const { locale, t } = useOpenPathI18n();

  return (
    <ul
      data-testid="request-history-list"
      className="divide-y divide-slate-200 rounded-lg border border-slate-200 bg-white shadow-sm"
    >
      {rows.map((row) => {
        const { latest } = row;
        const access = latest.access;
        const domain = getRequestDisplayName(row.domain, t);
        const viewRules = getViewRules(row);
        const details = [
          getDecisionLabel(latest, t),
          formatDecisionDate(getDecisionDate(latest), locale),
          latest.status === 'approved' && access?.state === 'none'
            ? t('domainRequests.history.noLongerInForce')
            : null,
          row.requests.length > 1
            ? t('domainRequests.history.requestCount', { count: row.requests.length })
            : null,
          latest.machineHostname ? formatMachineName(latest.machineHostname) : null,
        ].filter((detail) => detail !== null);

        const menuItems: RowMenuItem[] = [];
        if (access?.state === 'allowed') {
          menuItems.push({
            label: t('domainRequests.history.menu.duration'),
            onSelect: () => actions.openDuration(row),
          });
        }
        if (viewRules) {
          menuItems.push({
            label: t('domainRequests.history.menu.rules'),
            onSelect: viewRules,
          });
        }
        menuItems.push({
          label: t('domainRequests.history.menu.delete'),
          onSelect: () => actions.openClear([row]),
          danger: true,
        });

        return (
          <li
            key={row.key}
            data-testid="history-row"
            data-access={access?.state ?? 'unknown'}
            className="flex flex-wrap items-center gap-x-3 gap-y-2 p-3 sm:flex-nowrap"
          >
            <label className="flex h-11 w-11 shrink-0 items-center justify-center sm:h-8 sm:w-8">
              <input
                type="checkbox"
                checked={isSelected(row)}
                onChange={() => onToggle(row)}
                className="rounded border-slate-300"
                aria-label={t('domainRequests.table.selectDomain', { domain })}
              />
            </label>
            <div className="min-w-0 flex-1">
              <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
                <span data-testid="domain-name" className="break-all font-medium text-slate-800">
                  {domain}
                </span>
                <span className="min-w-0 text-sm text-slate-600 [overflow-wrap:anywhere]">
                  {getGroupName(row)}
                </span>
                {access ? <AccessBadge access={access} label={getAccessLabel(access, t)} /> : null}
              </div>
              <p className="mt-0.5 break-words text-xs text-slate-500">{details.join(' · ')}</p>
            </div>
            <div className="flex w-full items-center justify-end gap-2 sm:w-auto">
              {access ? (
                <Button
                  variant="outline"
                  size="sm"
                  className="min-h-11 sm:min-h-0"
                  disabled={actions.busyKey === row.key}
                  aria-label={
                    access.state === 'allowed'
                      ? t('domainRequests.history.revoke.aria', { domain })
                      : t('domainRequests.history.allow.aria', { domain })
                  }
                  onClick={() =>
                    access.state === 'allowed' ? actions.openRevoke(row) : actions.openAllow(row)
                  }
                >
                  {access.state === 'allowed'
                    ? t('domainRequests.history.revoke.action')
                    : t('domainRequests.history.allow.action')}
                </Button>
              ) : null}
              <RowMenu
                label={t('domainRequests.history.menu.aria', { domain })}
                items={menuItems}
                triggerClassName="flex min-h-11 min-w-11 items-center justify-center sm:min-h-0 sm:min-w-0"
              />
            </div>
          </li>
        );
      })}
    </ul>
  );
}
