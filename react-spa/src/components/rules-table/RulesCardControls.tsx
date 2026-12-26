import type React from 'react';
import { CheckSquare, Minus, Square } from 'lucide-react';
import type { SortConfig, SortDirection, SortField } from '../../hooks/useRuleTableSort';
import { useT } from '../../i18n/product-i18n';

interface RulesCardControlsProps {
  selection?: {
    isAllSelected?: boolean;
    hasSelection?: boolean;
    onToggleSelectAll?: () => void;
  };
  sort?: {
    sortConfig: SortConfig | null;
    onSortChange: (sortConfig: SortConfig | null) => void;
  };
}

const SORT_FIELDS: SortField[] = ['value', 'type', 'createdAt'];
const SORT_DIRECTIONS: SortDirection[] = ['asc', 'desc'];

/** The controls of the header row, for the card layout where that row is hidden. */
export function RulesCardControls({
  selection,
  sort,
}: RulesCardControlsProps): React.JSX.Element | null {
  const t = useT();
  if (!selection && !sort) return null;

  const columnNames: Record<SortField, string> = {
    value: t('rules.header.value'),
    type: t('rules.header.type'),
    createdAt: t('rules.header.date'),
  };
  const choices = SORT_FIELDS.flatMap((field) =>
    SORT_DIRECTIONS.map((direction) => ({
      key: `${field}:${direction}`,
      field,
      direction,
      label: t(direction === 'asc' ? 'rules.sort.ascending' : 'rules.sort.descending', {
        column: columnNames[field],
      }),
    }))
  );

  return (
    <div className="flex flex-wrap items-center justify-between gap-2 border-b border-slate-200 bg-slate-50 px-4 py-2 text-sm text-slate-600 md:hidden">
      {selection && (
        <button
          type="button"
          onClick={selection.onToggleSelectAll}
          className="flex min-h-8 items-center gap-2"
        >
          {selection.isAllSelected ? (
            <CheckSquare size={18} className="text-blue-600" />
          ) : selection.hasSelection ? (
            <Minus size={18} className="text-blue-400" />
          ) : (
            <Square size={18} className="text-slate-400" />
          )}
          {selection.isAllSelected ? t('common.deselectAll') : t('common.selectAll')}
        </button>
      )}
      {sort && (
        <label className="flex min-w-0 items-center gap-2">
          {t('rules.sort.label')}
          <select
            value={sort.sortConfig ? `${sort.sortConfig.field}:${sort.sortConfig.direction}` : ''}
            onChange={(event) => {
              const choice = choices.find(({ key }) => key === event.target.value);
              sort.onSortChange(
                choice ? { field: choice.field, direction: choice.direction } : null
              );
            }}
            className="min-h-8 min-w-0 rounded border border-slate-200 bg-white px-2"
          >
            <option value="">{t('rules.sort.none')}</option>
            {choices.map((choice) => (
              <option key={choice.key} value={choice.key}>
                {choice.label}
              </option>
            ))}
          </select>
        </label>
      )}
    </div>
  );
}
