import type { RefObject } from 'react';
import { Filter, Search } from 'lucide-react';
import type { ScopeFilter, SortOption, SourceFilter } from '../../hooks/useDomainRequestsState';
import { useT } from '../../i18n/product-i18n';
import type { HistoryAccessFilter } from '../../lib/request-history';

const SELECT_CLASS =
  'min-h-11 max-w-full px-3 py-2 border border-slate-200 rounded-lg focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-transparent sm:min-h-0';

/** Each select beyond search and page size is shown only when its handler is given. */
interface DomainRequestsFiltersProps {
  searchInputRef: RefObject<HTMLInputElement | null>;
  searchTerm: string;
  sortBy?: SortOption;
  sourceFilter?: SourceFilter;
  accessFilter?: HistoryAccessFilter;
  pageSize: number;
  admin?: boolean;
  scopeFilter?: ScopeFilter;
  groupFilter?: string;
  groupOptions?: readonly { value: string; label: string }[];
  myPendingCount?: number;
  allPendingCount?: number;
  onSearchChange: (value: string) => void;
  onSortChange?: (value: SortOption) => void;
  onSourceFilterChange?: (value: SourceFilter) => void;
  onAccessFilterChange?: (value: HistoryAccessFilter) => void;
  onPageSizeChange: (value: number) => void;
  onScopeFilterChange?: (value: ScopeFilter) => void;
  onGroupFilterChange?: (value: string) => void;
  onClearSearch: () => void;
}

export function DomainRequestsFilters({
  searchInputRef,
  searchTerm,
  sortBy = 'oldest',
  sourceFilter = 'all',
  accessFilter = 'all',
  pageSize,
  admin = false,
  scopeFilter = 'all',
  groupFilter = '',
  groupOptions = [],
  myPendingCount,
  allPendingCount,
  onSearchChange,
  onSortChange,
  onSourceFilterChange,
  onAccessFilterChange,
  onPageSizeChange,
  onScopeFilterChange,
  onGroupFilterChange,
  onClearSearch,
}: DomainRequestsFiltersProps) {
  const t = useT();

  return (
    <div className="bg-white border border-slate-200 rounded-lg p-4 shadow-sm">
      {admin && onScopeFilterChange && (
        <div className="mb-4 flex items-center gap-1 bg-slate-100 rounded-lg p-1 w-fit">
          <button
            type="button"
            onClick={() => onScopeFilterChange('my')}
            aria-pressed={scopeFilter === 'my'}
            className={`flex min-h-11 items-center gap-2 px-3 py-1.5 sm:min-h-0 rounded-md text-sm font-medium transition-colors ${scopeFilter === 'my' ? 'bg-white text-slate-900 shadow-sm' : 'text-slate-600 hover:text-slate-900'}`}
          >
            <span>{t('domainRequests.scope.myGroups')}</span>
            {myPendingCount === undefined ? null : (
              <span className="text-xs text-slate-500">{myPendingCount}</span>
            )}
          </button>
          <button
            type="button"
            onClick={() => onScopeFilterChange('all')}
            aria-pressed={scopeFilter === 'all'}
            className={`flex min-h-11 items-center gap-2 px-3 py-1.5 sm:min-h-0 rounded-md text-sm font-medium transition-colors ${scopeFilter === 'all' ? 'bg-white text-slate-900 shadow-sm' : 'text-slate-600 hover:text-slate-900'}`}
          >
            <span>{t('domainRequests.scope.allGroups')}</span>
            {allPendingCount === undefined ? null : (
              <span className="text-xs text-slate-500">{allPendingCount}</span>
            )}
          </button>
        </div>
      )}
      <div className="flex flex-wrap gap-4">
        <div className="relative min-w-0 flex-[1_1_16rem]">
          <Search size={18} className="absolute left-3 top-1/2 -translate-y-1/2 text-slate-400" />
          <input
            ref={searchInputRef}
            type="text"
            name="domain-requests-search"
            autoComplete="off"
            placeholder={t('domainRequests.filters.searchPlaceholder')}
            aria-label={t('domainRequests.filters.searchLabel')}
            title={t('domainRequests.filters.searchLabel')}
            value={searchTerm}
            onChange={(event) => onSearchChange(event.target.value)}
            onFocus={(event) => {
              if (event.currentTarget.value !== searchTerm) {
                onSearchChange(event.currentTarget.value);
              }
            }}
            className={`min-h-11 w-full pl-10 ${searchTerm.length > 0 ? 'pr-24' : 'pr-3'} py-2 sm:min-h-0 border border-slate-200 rounded-lg focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-transparent`}
          />
          {searchTerm.length > 0 ? (
            <button
              type="button"
              onClick={onClearSearch}
              aria-label={t('domainRequests.filters.clearSearchAria')}
              className="absolute right-2 top-1/2 -translate-y-1/2 text-xs px-2 py-1 rounded border border-slate-200 text-slate-600 hover:bg-slate-50"
            >
              {t('domainRequests.filters.clearSearch')}
            </button>
          ) : null}
        </div>

        <div className="flex min-w-0 flex-wrap items-center gap-2">
          <Filter size={18} className="text-slate-400" />
          {admin && onGroupFilterChange && (
            <select
              value={groupFilter}
              onChange={(event) => onGroupFilterChange(event.target.value)}
              aria-label={t('domainRequests.filters.groupAria')}
              className={SELECT_CLASS}
            >
              <option value="">{t('domainRequests.filters.group.all')}</option>
              {groupOptions.map((group) => (
                <option key={group.value} value={group.value}>
                  {group.label}
                </option>
              ))}
            </select>
          )}
          {onAccessFilterChange && (
            <select
              value={accessFilter}
              onChange={(event) => onAccessFilterChange(event.target.value as HistoryAccessFilter)}
              aria-label={t('domainRequests.filters.accessAria')}
              className={SELECT_CLASS}
            >
              <option value="all">{t('domainRequests.filters.access.all')}</option>
              <option value="with-access">{t('domainRequests.filters.access.with')}</option>
              <option value="without-access">{t('domainRequests.filters.access.without')}</option>
            </select>
          )}
          {onSortChange && (
            <select
              value={sortBy}
              onChange={(event) => onSortChange(event.target.value as SortOption)}
              aria-label={t('domainRequests.filters.sortAria')}
              className={SELECT_CLASS}
            >
              <option value="newest">{t('domainRequests.filters.sort.newest')}</option>
              <option value="oldest">{t('domainRequests.filters.sort.oldest')}</option>
            </select>
          )}
          {onSourceFilterChange && (
            <select
              value={sourceFilter}
              onChange={(event) => onSourceFilterChange(event.target.value as SourceFilter)}
              aria-label={t('domainRequests.filters.sourceAria')}
              className={SELECT_CLASS}
            >
              <option value="all">{t('domainRequests.filters.source.all')}</option>
              <option value="firefox-extension">
                {t('domainRequests.filters.source.firefox')}
              </option>
              <option value="manual">{t('domainRequests.filters.source.manual')}</option>
            </select>
          )}
          <select
            value={String(pageSize)}
            onChange={(event) => onPageSizeChange(Number(event.target.value))}
            aria-label={t('domainRequests.filters.pageSizeAria')}
            className={SELECT_CLASS}
          >
            <option value="10">{t('domainRequests.filters.pageSize', { count: 10 })}</option>
            <option value="20">{t('domainRequests.filters.pageSize', { count: 20 })}</option>
            <option value="50">{t('domainRequests.filters.pageSize', { count: 50 })}</option>
          </select>
        </div>
      </div>
    </div>
  );
}
