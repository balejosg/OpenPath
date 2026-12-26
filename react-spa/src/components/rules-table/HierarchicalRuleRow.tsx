import React from 'react';
import {
  CheckSquare,
  Edit2,
  Loader2,
  Power,
  PowerOff,
  Save,
  Square,
  Trash2,
  X,
} from 'lucide-react';
import { cn } from '../../lib/utils';
import { getRuleTypeBadge } from '../../lib/ruleDetection';
import { expiresAtMidnight, formatRuleExpiryTime, type Rule } from '../../lib/rules';
import type { EditOrigin } from '../../hooks/useRuleEditor';
import { useOpenPathI18n } from '../../i18n/product-i18n';
import { EditableText } from './EditableText';

interface HierarchicalRuleRowProps {
  rule: Rule;
  isEditing: boolean;
  isSaving: boolean;
  isSelected: boolean;
  hasSelectionFeature: boolean;
  canEdit: boolean;
  readOnly: boolean;
  editOrigin?: EditOrigin;
  editValue: string;
  onToggleSelection?: (id: string) => void;
  onStartEdit: (rule: Rule, origin?: EditOrigin) => void;
  onSaveEdit: () => Promise<void>;
  onCancelEdit: () => void;
  onDelete: (rule: Rule) => void;
  onToggleEnabled?: (rule: Rule) => void;
  onSetEditValue: (value: string) => void;
  onHandleEditKeyDown: (event: React.KeyboardEvent<HTMLInputElement>) => void;
}

export const HierarchicalRuleRow: React.FC<HierarchicalRuleRowProps> = ({
  canEdit,
  editOrigin,
  editValue,
  hasSelectionFeature,
  isEditing,
  isSaving,
  isSelected,
  onCancelEdit,
  onDelete,
  onToggleEnabled,
  onHandleEditKeyDown,
  onSaveEdit,
  onSetEditValue,
  onStartEdit,
  onToggleSelection,
  readOnly,
  rule,
}) => {
  const { locale, t } = useOpenPathI18n();
  return (
    <tr
      role="row"
      data-rule-id={rule.id}
      className={cn(
        'bg-white hover:bg-slate-50 transition-colors group',
        hasSelectionFeature ? 'max-md:relative max-md:pl-16' : 'max-md:pl-8',
        rule.enabled === false && 'opacity-60',
        isSelected && 'bg-blue-50 hover:bg-blue-100',
        isEditing && 'bg-amber-50 hover:bg-amber-50'
      )}
    >
      {hasSelectionFeature && (
        <td
          role="cell"
          className="max-md:absolute max-md:left-5 max-md:top-3 max-md:min-w-0 md:px-4 md:py-2"
        >
          <button
            onClick={() => onToggleSelection?.(rule.id)}
            className="p-1 text-slate-400 hover:text-slate-600 transition-colors"
            title={isSelected ? t('common.deselect') : t('common.select')}
            disabled={isEditing}
          >
            {isSelected ? (
              <CheckSquare size={18} className="text-blue-600" />
            ) : (
              <Square size={18} />
            )}
          </button>
        </td>
      )}
      {/* Out of the layout on a card, not hidden: the column names are matched by position. */}
      <td role="cell" className="max-md:sr-only max-md:min-w-0 md:px-4 md:py-2"></td>
      <td role="cell" className="md:py-2 md:pl-12 md:pr-4">
        <div className="flex items-center gap-2">
          <span className="text-slate-300">↳</span>
          {isEditing ? (
            <input
              type="text"
              value={editValue}
              onChange={(e) => onSetEditValue(e.target.value)}
              onKeyDown={onHandleEditKeyDown}
              className="flex-1 px-2 py-1 text-sm font-mono border border-amber-300 rounded focus:ring-2 focus:ring-amber-500 focus:border-amber-500 outline-none bg-white"
              autoFocus={editOrigin !== 'comment'}
              data-testid="edit-value-input"
            />
          ) : (
            <EditableText
              className="text-sm font-mono text-slate-600 break-all"
              onStartEdit={canEdit ? () => onStartEdit(rule, 'value') : undefined}
              title={canEdit ? t('rules.row.clickToEdit') : undefined}
              editOrigin="value"
            >
              {rule.value}
            </EditableText>
          )}
        </div>
      </td>
      <td role="cell" className="md:px-4 md:py-2">
        <div className="flex items-center gap-1.5 flex-wrap">
          <span className="text-xs px-2 py-0.5 rounded bg-slate-100 text-slate-600 border border-slate-200">
            {getRuleTypeBadge(rule.type, locale)}
          </span>
          {rule.enabled === false && (
            <span className="inline-flex items-center px-2 py-0.5 text-xs rounded-full border font-medium bg-slate-100 text-slate-500 border-slate-200">
              {t('rules.row.disabled')}
            </span>
          )}
          {rule.untilClassEnds ? (
            <span className="inline-flex items-center px-2 py-0.5 text-xs rounded-full border font-medium bg-amber-50 text-amber-700 border-amber-200">
              {t('rules.row.untilClassEnds')}
            </span>
          ) : rule.expiresAt ? (
            <span className="inline-flex items-center px-2 py-0.5 text-xs rounded-full border font-medium bg-amber-50 text-amber-700 border-amber-200">
              {expiresAtMidnight(rule.expiresAt)
                ? t('rules.row.todayOnly')
                : t('rules.row.expiresAt', { time: formatRuleExpiryTime(rule.expiresAt) })}
            </span>
          ) : null}
        </div>
      </td>
      {!readOnly && (
        <td role="cell" className="text-right md:px-4 md:py-2">
          {isEditing ? (
            <div className="flex items-center justify-end gap-1">
              <button
                onClick={() => void onSaveEdit()}
                disabled={isSaving || !editValue.trim()}
                className="p-1.5 text-green-600 hover:text-green-700 hover:bg-green-50 rounded transition-colors disabled:opacity-50 disabled:cursor-not-allowed"
                title={t('rules.row.saveHint')}
                data-testid="save-edit-button"
              >
                {isSaving ? <Loader2 size={14} className="animate-spin" /> : <Save size={14} />}
              </button>
              <button
                onClick={onCancelEdit}
                disabled={isSaving}
                className="p-1.5 text-slate-400 hover:text-slate-600 hover:bg-slate-100 rounded transition-colors disabled:opacity-50"
                title={t('rules.row.cancelHint')}
                data-testid="cancel-edit-button"
              >
                <X size={14} />
              </button>
            </div>
          ) : (
            <div className="flex items-center justify-end gap-1 opacity-0 group-hover:opacity-100 group-has-focus-visible:opacity-100 touch:opacity-100 transition-opacity">
              {canEdit && (
                <button
                  onClick={(e) => {
                    e.stopPropagation();
                    onStartEdit(rule);
                  }}
                  data-edit-origin="button"
                  className="p-1.5 text-slate-400 hover:text-blue-600 hover:bg-blue-50 rounded transition-colors"
                  title={t('common.edit')}
                  data-testid="edit-button"
                >
                  <Edit2 size={14} />
                </button>
              )}
              {onToggleEnabled && (
                <button
                  onClick={(e) => {
                    e.stopPropagation();
                    onToggleEnabled(rule);
                  }}
                  className="p-1.5 text-slate-400 hover:text-amber-600 hover:bg-amber-50 rounded transition-colors"
                  title={rule.enabled === false ? t('rules.row.enable') : t('rules.row.disable')}
                  data-testid="toggle-enabled-button"
                >
                  {rule.enabled === false ? <Power size={14} /> : <PowerOff size={14} />}
                </button>
              )}
              <button
                onClick={(e) => {
                  e.stopPropagation();
                  onDelete(rule);
                }}
                className="p-1.5 text-slate-400 hover:text-red-600 hover:bg-red-50 rounded transition-colors"
                title={t('common.delete')}
              >
                <Trash2 size={14} />
              </button>
            </div>
          )}
        </td>
      )}
    </tr>
  );
};
