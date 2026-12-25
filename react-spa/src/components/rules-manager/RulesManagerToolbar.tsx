import type { ExportFormat } from '../../lib/exportRules';
import { getRuleTypeBadge } from '../../lib/rules';
import type { RuleIntent, RuleIntentDetectionResult } from '../../lib/ruleDetection';
import { ExportDropdown } from '../ExportDropdown';
import { Button } from '../ui/Button';
import { AlertCircle, Ban, Check, Info, Plus, Search, Upload } from 'lucide-react';
import { cn } from '../../lib/utils';
import { useOpenPathI18n } from '../../i18n/product-i18n';

interface RulesManagerToolbarProps {
  readOnly: boolean;
  search: string;
  countsAll: number;
  ruleIntent?: RuleIntent;
  newValue: string;
  adding: boolean;
  loading: boolean;
  inputError: string;
  validationError: string;
  rulesCount: number;
  detectedType:
    | (Pick<
        RuleIntentDetectionResult,
        'type' | 'confidence' | 'alreadyCoveredByRoot' | 'extractedHost' | 'suggestedIntent'
      > & { cleanedValue?: string })
    | null;
  onSearchChange: (value: string) => void;
  onRuleIntentChange?: (intent: RuleIntent) => void;
  onInputChange: (value: string) => void;
  onAddRule: () => void;
  onAddWholeDomain?: () => void;
  onAddKeyDown: (event: React.KeyboardEvent<HTMLInputElement>) => void;
  onOpenImport: () => void;
  onExport: (format: ExportFormat) => void;
}

export function RulesManagerToolbar({
  readOnly,
  search,
  countsAll,
  ruleIntent = 'allow',
  newValue,
  adding,
  loading,
  inputError,
  validationError,
  rulesCount,
  detectedType,
  onSearchChange,
  onRuleIntentChange,
  onInputChange,
  onAddRule,
  onAddWholeDomain,
  onAddKeyDown,
  onOpenImport,
  onExport,
}: RulesManagerToolbarProps) {
  const { locale, t } = useOpenPathI18n();
  const isAllowRule = detectedType?.type === 'whitelist' || detectedType?.type === 'allowed_path';
  const alreadyCoveredByRoot = detectedType?.alreadyCoveredByRoot;
  const addDisabled =
    adding || !newValue.trim() || !!validationError || Boolean(alreadyCoveredByRoot);
  const addPlaceholder =
    ruleIntent === 'block'
      ? t('rules.manager.addPlaceholderBlock')
      : t('rules.manager.addPlaceholderAllow');

  return (
    <>
      <div className="flex flex-col lg:flex-row gap-4">
        <div className="relative flex-1">
          <Search size={16} className="absolute left-3 top-1/2 -translate-y-1/2 text-slate-400" />
          <input
            type="text"
            placeholder={t('rules.manager.searchPlaceholder', { count: String(countsAll) })}
            value={search}
            onChange={(event) => onSearchChange(event.target.value)}
            className="w-full pl-9 pr-4 py-2 border border-slate-200 rounded-lg text-sm focus:ring-2 focus:ring-blue-500 focus:border-blue-500 outline-none"
          />
        </div>

        <div className="flex flex-wrap sm:flex-nowrap gap-2 lg:w-auto w-full">
          {!readOnly && (
            <>
              <div
                role="group"
                aria-label={t('rules.manager.intentAriaLabel')}
                className="inline-flex rounded-lg border border-slate-200 bg-slate-100 p-0.5 shrink-0"
              >
                <button
                  type="button"
                  aria-pressed={ruleIntent === 'allow'}
                  onClick={() => onRuleIntentChange?.('allow')}
                  className={cn(
                    'inline-flex items-center gap-1 rounded-md px-2.5 py-1.5 text-xs font-semibold transition-colors',
                    ruleIntent === 'allow'
                      ? 'bg-white text-green-700 shadow-sm'
                      : 'text-slate-600 hover:text-slate-900'
                  )}
                >
                  <Check size={13} />
                  {t('rules.manager.intentAllow')}
                </button>
                <button
                  type="button"
                  aria-pressed={ruleIntent === 'block'}
                  onClick={() => onRuleIntentChange?.('block')}
                  className={cn(
                    'inline-flex items-center gap-1 rounded-md px-2.5 py-1.5 text-xs font-semibold transition-colors',
                    ruleIntent === 'block'
                      ? 'bg-white text-red-700 shadow-sm'
                      : 'text-slate-600 hover:text-slate-900'
                  )}
                >
                  <Ban size={13} />
                  {t('rules.manager.intentBlock')}
                </button>
              </div>
              <div className="flex-1 sm:w-72">
                <input
                  type="text"
                  placeholder={addPlaceholder}
                  value={newValue}
                  onChange={(event) => onInputChange(event.target.value)}
                  onKeyDown={onAddKeyDown}
                  className={cn(
                    'w-full px-4 py-2 border rounded-lg text-sm focus:ring-2 focus:ring-blue-500 outline-none',
                    inputError || validationError
                      ? 'border-red-300 focus:ring-red-500'
                      : 'border-slate-200'
                  )}
                />
              </div>
              <Button onClick={onAddRule} disabled={addDisabled} isLoading={adding} size="md">
                <Plus size={16} className="mr-1" />
                {t('common.add')}
              </Button>
              <Button
                variant="outline"
                onClick={onOpenImport}
                size="md"
                title={t('rules.manager.importTitle')}
              >
                <Upload size={16} className="mr-1" />
                {t('common.import')}
              </Button>
            </>
          )}
          <ExportDropdown onExport={onExport} rulesCount={rulesCount} disabled={loading} />
        </div>
      </div>

      {detectedType && alreadyCoveredByRoot && !inputError && !validationError && (
        <div className="text-xs text-amber-800 bg-amber-50 border border-amber-200 rounded-lg px-3 py-2 flex flex-wrap items-center gap-2 -mt-2">
          <Info size={14} className="shrink-0 text-amber-700" />
          <span>
            {t('rules.manager.alreadyCovered', {
              value: detectedType.cleanedValue ?? newValue.trim(),
              rootDomain: alreadyCoveredByRoot,
            })}
          </span>
          {onRuleIntentChange && (
            <button
              type="button"
              onClick={() => onRuleIntentChange('block')}
              className="font-semibold text-red-700 underline hover:text-red-900"
            >
              {t('rules.manager.blockInstead')}
            </button>
          )}
        </div>
      )}

      {detectedType && !alreadyCoveredByRoot && !inputError && !validationError && (
        <div className="text-xs text-slate-500 flex flex-wrap items-center gap-2 -mt-2">
          <span className="inline-flex items-center gap-1">
            <Info size={12} />
            {t('rules.manager.willBeAddedAs')}{' '}
            <span className={cn('font-medium', isAllowRule ? 'text-green-600' : 'text-red-600')}>
              {getRuleTypeBadge(detectedType.type, locale)}
            </span>
            {detectedType.confidence === 'medium' && (
              <span className="text-amber-600"> {t('rules.manager.suggested')}</span>
            )}
          </span>
          {detectedType.type === 'allowed_path' &&
            detectedType.extractedHost &&
            onAddWholeDomain && (
              <button
                type="button"
                disabled={adding}
                onClick={onAddWholeDomain}
                className="inline-flex items-center rounded-md border border-green-200 bg-green-50 px-2 py-0.5 text-xs font-medium text-green-800 hover:bg-green-100 disabled:opacity-50"
              >
                {t('rules.manager.allowWholeDomain', { domain: detectedType.extractedHost })}
              </button>
            )}
        </div>
      )}

      {validationError && !inputError && (
        <div className="text-red-500 text-xs flex flex-wrap items-center gap-2 -mt-2">
          <span className="inline-flex items-center gap-1">
            <AlertCircle size={12} />
            {validationError}
          </span>
          {detectedType?.suggestedIntent === 'block' && onRuleIntentChange && (
            <button
              type="button"
              onClick={() => onRuleIntentChange('block')}
              className="font-semibold text-blue-700 underline hover:text-blue-900"
            >
              {t('rules.manager.switchToBlock')}
            </button>
          )}
        </div>
      )}

      {inputError && (
        <p className="text-red-500 text-xs flex items-center gap-1 -mt-2">
          <AlertCircle size={12} />
          {inputError}
        </p>
      )}
    </>
  );
}
