import { Search } from 'lucide-react';
import { useT } from '../../i18n/product-i18n';

export type GroupStatusFilter = 'all' | 'Active' | 'Inactive';

interface GroupsFilterBarProps {
  search: string;
  status: GroupStatusFilter;
  onSearchChange: (value: string) => void;
  onStatusChange: (value: GroupStatusFilter) => void;
}

export function GroupsFilterBar({
  search,
  status,
  onSearchChange,
  onStatusChange,
}: GroupsFilterBarProps) {
  const t = useT();
  const statusOptions: { value: GroupStatusFilter; label: string }[] = [
    { value: 'all', label: t('groups.filters.statusAll') },
    { value: 'Active', label: t('groups.filters.statusActive') },
    { value: 'Inactive', label: t('groups.filters.statusInactive') },
  ];

  return (
    <div className="flex flex-col sm:flex-row sm:items-center gap-2">
      <div className="relative flex-1 sm:max-w-sm">
        <Search
          size={16}
          className="absolute left-3 top-1/2 -translate-y-1/2 text-slate-400"
          aria-hidden="true"
        />
        <input
          type="search"
          value={search}
          onChange={(event) => onSearchChange(event.target.value)}
          placeholder={t('groups.filters.searchPlaceholder')}
          aria-label={t('groups.filters.searchLabel')}
          title={t('groups.filters.searchTitle')}
          className="w-full border border-slate-300 rounded-lg pl-9 pr-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 outline-none"
        />
      </div>
      <div
        role="group"
        aria-label={t('groups.filters.statusLabel')}
        className="flex items-center gap-1 bg-slate-100 rounded-lg p-1 self-start"
      >
        {statusOptions.map((option) => (
          <button
            key={option.value}
            type="button"
            onClick={() => onStatusChange(option.value)}
            aria-pressed={status === option.value}
            className={`px-3 py-1 rounded-md text-sm font-medium transition-colors ${status === option.value ? 'bg-white text-slate-900 shadow-sm' : 'text-slate-600 hover:text-slate-900'}`}
          >
            {option.label}
          </button>
        ))}
      </div>
    </div>
  );
}
