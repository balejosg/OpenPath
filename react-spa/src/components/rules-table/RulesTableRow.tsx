import React from 'react';
import {
  Ban,
  Check,
  CheckSquare,
  Edit2,
  Loader2,
  Power,
  PowerOff,
  Route,
  Save,
  Square,
  Trash2,
  X,
} from 'lucide-react';
import { cn } from '../../lib/utils';
import { getRuleTypeBadge } from '../../lib/ruleDetection';
import type { Rule, RuleType } from '../../lib/rules';
import { categorizeRuleType } from '../../lib/rules';
import type { EditOrigin } from '../../hooks/useRuleEditor';
import { useOpenPathI18n } from '../../i18n/product-i18n';
import { EditableText } from './EditableText';

interface RulesTableRowProps {
  rule: Rule;
  isEditing: boolean;
  isSaving: boolean;
  isSelected: boolean;
  hasSelectionFeature: boolean;
  readOnly: boolean;
  editOrigin?: EditOrigin;
  editValue: string;
  editComment: string;
  onToggleSelection?: (id: string) => void;
  onStartEdit: (rule: Rule, origin?: EditOrigin) => void;
  onSaveEdit: () => Promise<void>;
  onCancelEdit: () => void;
  onDelete: (rule: Rule) => void;
  onToggleEnabled?: (rule: Rule) => void;
  onSetEditValue: (value: string) => void;
  onSetEditComment: (value: string) => void;
  onHandleEditKeyDown: (event: React.KeyboardEvent<HTMLInputElement>) => void;
  canEdit: boolean;
  hasOnSave: boolean;
  formatDate: (dateString: string) => string;
}

function getTypeIcon(type: RuleType) {
  switch (type) {
    case 'whitelist':
      return <Check size={12} className="text-green-600" />;
    case 'blocked_subdomain':
      return <Ban size={12} className="text-red-600" />;
    case 'blocked_path':
      return <Route size={12} className="text-red-600" />;
    case 'allowed_path':
      return <Route size={12} className="text-green-600" />;
  }
}

function getTypeBadgeClass(type: RuleType) {
  return categorizeRuleType(type) === 'allowed'
    ? 'bg-green-100 text-green-700 border-green-200'
    : 'bg-red-100 text-red-700 border-red-200';
}

export const RulesTableRow: React.FC<RulesTableRowProps> = ({
  canEdit,
  editComment,
  editOrigin,
  editValue,
  formatDate,
  hasOnSave,
  hasSelectionFeature,
  isEditing,
  isSaving,
  isSelected,
  onCancelEdit,
  onDelete,
  onToggleEnabled,
  onHandleEditKeyDown,
  onSaveEdit,
  onSetEditComment,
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
        'hover:bg-slate-50 transition-colors group',
        hasSelectionFeature && 'max-md:relative max-md:pl-14',
        rule.enabled === false && 'opacity-60',
        isSelected && 'bg-blue-50 hover:bg-blue-100',
        isEditing && 'bg-amber-50 hover:bg-amber-50'
      )}
    >
      {hasSelectionFeature && (
        <td
          role="cell"
          className="max-md:absolute max-md:left-3 max-md:top-3 max-md:min-w-0 md:px-2 md:py-3 xl:px-4"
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
      <td role="cell" data-label={t('rules.header.value')} className="md:px-2 md:py-3 xl:px-4">
        {isEditing ? (
          <input
            type="text"
            value={editValue}
            onChange={(e) => onSetEditValue(e.target.value)}
            onKeyDown={onHandleEditKeyDown}
            className="w-full px-2 py-1 text-sm font-mono border border-amber-300 rounded focus:ring-2 focus:ring-amber-500 focus:border-amber-500 outline-none bg-white"
            autoFocus={editOrigin !== 'comment'}
            data-testid="edit-value-input"
          />
        ) : (
          <EditableText
            className="text-sm text-slate-800 font-mono break-all"
            onStartEdit={hasOnSave ? () => onStartEdit(rule, 'value') : undefined}
            title={hasOnSave ? t('rules.row.clickToEdit') : undefined}
            editOrigin="value"
          >
            {rule.value}
          </EditableText>
        )}
      </td>
      <td role="cell" data-label={t('rules.header.type')} className="md:px-2 md:py-3 xl:px-4">
        <div className="flex items-center gap-1.5 flex-wrap">
          <span
            className={cn(
              'inline-flex items-center gap-1 px-2 py-0.5 text-xs rounded-full border font-medium',
              getTypeBadgeClass(rule.type)
            )}
          >
            {getTypeIcon(rule.type)}
            {getRuleTypeBadge(rule.type, locale)}
          </span>
          {rule.enabled === false && (
            <span className="inline-flex items-center px-2 py-0.5 text-xs rounded-full border font-medium bg-slate-100 text-slate-500 border-slate-200">
              {t('rules.row.disabled')}
            </span>
          )}
        </div>
      </td>
      <td role="cell" data-label={t('rules.header.comment')} className="md:px-2 md:py-3 xl:px-4">
        {isEditing ? (
          <input
            type="text"
            value={editComment}
            onChange={(e) => onSetEditComment(e.target.value)}
            onKeyDown={onHandleEditKeyDown}
            placeholder={t('rules.row.commentPlaceholder')}
            className="w-full px-2 py-1 text-sm border border-amber-300 rounded focus:ring-2 focus:ring-amber-500 focus:border-amber-500 outline-none bg-white"
            autoFocus={editOrigin === 'comment'}
            data-testid="edit-comment-input"
          />
        ) : (
          <EditableText
            className="block max-w-xs truncate text-sm text-slate-500 max-xl:whitespace-normal touch:whitespace-normal [overflow-wrap:anywhere]"
            onStartEdit={hasOnSave ? () => onStartEdit(rule, 'comment') : undefined}
            title={[rule.comment, hasOnSave ? t('rules.row.clickToEdit') : null]
              .filter(Boolean)
              .join('\n')}
            description={rule.comment && hasOnSave ? t('rules.row.clickToEdit') : undefined}
            ariaLabel={rule.comment ? undefined : t('rules.row.editComment')}
            editOrigin="comment"
          >
            {rule.comment ?? '-'}
          </EditableText>
        )}
      </td>
      <td
        role="cell"
        data-label={t('rules.header.date')}
        className="hidden sm:table-cell md:px-2 md:py-3 xl:px-4"
      >
        <span className="text-xs text-slate-400">{formatDate(rule.createdAt)}</span>
      </td>
      {!readOnly && (
        <td role="cell" className="md:px-2 md:py-3 xl:px-4">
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
                  onClick={() => onStartEdit(rule)}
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
                  onClick={() => onToggleEnabled(rule)}
                  className="p-1.5 text-slate-400 hover:text-amber-600 hover:bg-amber-50 rounded transition-colors"
                  title={rule.enabled === false ? t('rules.row.enable') : t('rules.row.disable')}
                  data-testid="toggle-enabled-button"
                >
                  {rule.enabled === false ? <Power size={14} /> : <PowerOff size={14} />}
                </button>
              )}
              <button
                onClick={() => onDelete(rule)}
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
