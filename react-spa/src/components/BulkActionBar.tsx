import React, { useLayoutEffect, useRef } from 'react';
import { Trash2, X } from 'lucide-react';
import { Button } from './ui/Button';
import { cn } from '../lib/utils';
import { useT } from '../i18n/product-i18n';

const HEIGHT_VARIABLE = '--bulk-bar-height';

interface BulkActionBarProps {
  selectedCount: number;
  onDelete: () => void;
  onClear: () => void;
  onDisable?: () => void;
  onEnable?: () => void;
  isDeleting?: boolean;
  className?: string;
}

/**
 * BulkActionBar - Floating action bar for bulk operations on selected items.
 */
export const BulkActionBar: React.FC<BulkActionBarProps> = ({
  selectedCount,
  onDelete,
  onClear,
  onDisable,
  onEnable,
  isDeleting = false,
  className,
}) => {
  const t = useT();
  const barRef = useRef<HTMLDivElement>(null);
  const isVisible = selectedCount > 0;

  // The bar floats, so the page and the toasts need to know how tall it is.
  useLayoutEffect(() => {
    const bar = barRef.current;
    if (!bar) return undefined;
    const { style } = document.documentElement;
    const publish = () => {
      style.setProperty(HEIGHT_VARIABLE, `${String(bar.offsetHeight)}px`);
    };
    publish();
    const observer = typeof ResizeObserver === 'undefined' ? null : new ResizeObserver(publish);
    observer?.observe(bar);
    return () => {
      observer?.disconnect();
      style.removeProperty(HEIGHT_VARIABLE);
    };
  }, [isVisible]);

  if (!isVisible) return null;

  return (
    <>
      {/* Lets the page scroll its last row out from behind the bar. */}
      <div aria-hidden="true" style={{ height: `calc(var(${HEIGHT_VARIABLE}, 0px) + 1.5rem)` }} />
      <div
        ref={barRef}
        className={cn(
          'fixed bottom-6 left-3 right-3 z-50 sm:left-1/2 sm:right-auto sm:-translate-x-1/2',
          'bg-slate-900 text-white rounded-lg shadow-2xl',
          'flex flex-wrap items-center gap-x-4 gap-y-2 px-4 py-3 sm:flex-nowrap',
          'animate-in slide-in-from-bottom-4 fade-in duration-200',
          className
        )}
      >
        {/* Selection count */}
        <span className="text-sm font-medium whitespace-nowrap">
          {t('bulkActionBar.selectedCount', { count: String(selectedCount) })}
        </span>

        {/* Divider */}
        <div className="w-px h-6 bg-slate-700 max-sm:hidden" />

        {/* Actions */}
        <div className="flex flex-wrap items-center gap-2 sm:flex-nowrap">
          {onDisable && (
            <Button
              onClick={onDisable}
              disabled={isDeleting}
              size="sm"
              className="bg-slate-600 hover:bg-slate-700 text-white border-0"
            >
              {t('rulesActions.bulkDisableButton')}
            </Button>
          )}

          {onEnable && (
            <Button
              onClick={onEnable}
              disabled={isDeleting}
              size="sm"
              className="bg-slate-600 hover:bg-slate-700 text-white border-0"
            >
              {t('rulesActions.bulkEnableButton')}
            </Button>
          )}

          <Button
            onClick={onDelete}
            disabled={isDeleting}
            isLoading={isDeleting}
            size="sm"
            className="bg-red-600 hover:bg-red-700 text-white border-0"
          >
            <Trash2 size={14} className="mr-1" />
            {t('common.delete')}
          </Button>

          <button
            onClick={onClear}
            disabled={isDeleting}
            className="p-2 text-slate-400 hover:text-white hover:bg-slate-800 rounded transition-colors disabled:opacity-50"
            title={t('bulkActionBar.cancelSelection')}
          >
            <X size={16} />
          </button>
        </div>
      </div>
    </>
  );
};

export default BulkActionBar;
