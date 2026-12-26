import type { GroupVisibility } from '@openpath/shared';
import { useId, useState } from 'react';
import { AlertCircle, Loader2, Trash2 } from 'lucide-react';
import { useT } from '../../i18n/product-i18n';
import type { GroupDeleteError, GroupDeletionState } from '../../hooks/useGroupSettings';

export interface GroupSettingsFormProps {
  saving: boolean;
  slug?: string;
  description: string;
  status: 'Active' | 'Inactive';
  visibility: GroupVisibility;
  error: string | null;
  onDescriptionChange: (value: string) => void;
  onStatusChange: (value: 'Active' | 'Inactive') => void;
  onVisibilityChange: (value: GroupVisibility) => void;
  onSave: () => void;
  onCancel: () => void;
  deletion?: GroupDeletionState;
  deleting?: boolean;
  deleteError?: GroupDeleteError | null;
  onDelete?: () => void;
}

export function GroupSettingsForm({
  saving,
  slug,
  description,
  status,
  visibility,
  error,
  onDescriptionChange,
  onStatusChange,
  onVisibilityChange,
  onSave,
  onCancel,
  deletion,
  deleting = false,
  deleteError = null,
  onDelete,
}: GroupSettingsFormProps) {
  const t = useT();
  const displayNameId = useId();
  const displayNameHintId = useId();
  const [confirmingDelete, setConfirmingDelete] = useState(false);
  const showDeleteSection =
    onDelete !== undefined && deletion?.kind === 'ready' && deletion.canDelete;
  const usages = deletion?.kind === 'ready' ? deletion.usages : [];
  const reasonLabel = (reason: string): string => {
    if (reason === 'default') return t('groups.delete.reason.default');
    if (reason === 'active') return t('groups.delete.reason.active');
    return t('groups.delete.reason.schedule');
  };
  const deleteErrorMessage =
    deleteError === 'in-use'
      ? t('groups.delete.error.inUse')
      : deleteError === 'forbidden'
        ? t('groups.delete.error.forbidden')
        : deleteError === 'failed'
          ? t('groups.delete.error.failed')
          : null;

  return (
    <div className="space-y-4">
      {slug && (
        <p className="text-xs text-slate-500">{t('groups.configureModal.slug', { slug })}</p>
      )}
      <div>
        <label htmlFor={displayNameId} className="block text-sm font-medium text-slate-700 mb-1">
          {t('groups.configureModal.displayNameLabel')}
        </label>
        <input
          type="text"
          id={displayNameId}
          aria-describedby={displayNameHintId}
          value={description}
          onChange={(event) => onDescriptionChange(event.target.value)}
          className="w-full border border-slate-300 rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 outline-none"
        />
        <p id={displayNameHintId} className="mt-1 text-xs text-slate-500">
          {t('groups.configureModal.displayNameHint')}
        </p>
      </div>
      <div>
        <label className="block text-sm font-medium text-slate-700 mb-2">
          {t('groups.configureModal.statusLabel')}
        </label>
        <div className="flex gap-3">
          <button
            onClick={() => onStatusChange('Active')}
            className={`px-4 py-2 rounded-lg border text-sm font-medium transition-colors ${status === 'Active' ? 'bg-green-50 border-green-200 text-green-700' : 'bg-white border-slate-200 text-slate-600 hover:bg-slate-50'}`}
          >
            {t('common.status.active')}
          </button>
          <button
            onClick={() => onStatusChange('Inactive')}
            className={`px-4 py-2 rounded-lg border text-sm font-medium transition-colors ${status === 'Inactive' ? 'bg-slate-100 border-slate-300 text-slate-700' : 'bg-white border-slate-200 text-slate-600 hover:bg-slate-50'}`}
          >
            {t('common.status.inactive')}
          </button>
        </div>
      </div>
      <div>
        <label className="block text-sm font-medium text-slate-700 mb-2">
          {t('groups.configureModal.visibilityLabel')}
        </label>
        <div className="flex gap-3">
          <button
            onClick={() => onVisibilityChange('private')}
            className={`px-4 py-2 rounded-lg border text-sm font-medium transition-colors ${visibility === 'private' ? 'bg-slate-100 border-slate-300 text-slate-800' : 'bg-white border-slate-200 text-slate-600 hover:bg-slate-50'}`}
          >
            {t('groups.configureModal.visibilityPrivate')}
          </button>
          <button
            onClick={() => onVisibilityChange('instance_public')}
            className={`px-4 py-2 rounded-lg border text-sm font-medium transition-colors ${visibility === 'instance_public' ? 'bg-blue-50 border-blue-200 text-blue-700' : 'bg-white border-slate-200 text-slate-600 hover:bg-slate-50'}`}
          >
            {t('groups.configureModal.visibilityPublic')}
          </button>
        </div>
        <p className="text-xs text-slate-500 mt-2">
          {t('groups.configureModal.visibilityPublicHint')}
        </p>
      </div>
      {error && (
        <p className="text-sm text-red-600 flex items-start gap-2">
          <AlertCircle size={16} className="mt-0.5 flex-shrink-0" />
          <span>{error}</span>
        </p>
      )}
      <div className="flex gap-3 pt-2">
        <button
          onClick={onCancel}
          disabled={saving}
          className="flex-1 px-4 py-2 border border-slate-300 rounded-lg text-slate-700 hover:bg-slate-50 disabled:opacity-50 touch:min-h-11"
        >
          {t('common.cancel')}
        </button>
        <button
          onClick={onSave}
          disabled={saving}
          className="flex-1 px-4 py-2 bg-blue-600 text-white rounded-lg hover:bg-blue-700 font-medium disabled:opacity-50 flex items-center justify-center gap-2 touch:min-h-11"
        >
          {saving && <Loader2 size={16} className="animate-spin" />}
          {t('common.saveChanges')}
        </button>
      </div>
      {showDeleteSection && (
        <div className="mt-6 border-t border-slate-200 pt-4" data-testid="group-delete-section">
          <h3 className="text-sm font-semibold text-red-700">{t('groups.delete.title')}</h3>
          {usages.length > 0 ? (
            <div className="mt-2 rounded-lg border border-amber-200 bg-amber-50 p-3 text-sm text-amber-900">
              <p>{t('groups.delete.inUseIntro')}</p>
              <ul className="mt-2 list-disc space-y-1 pl-5">
                {usages.map((usage) => (
                  <li key={usage.classroomId}>
                    <span className="font-medium">{usage.classroomName}</span>
                    {' — '}
                    {usage.reasons.map(reasonLabel).join(', ')}
                  </li>
                ))}
              </ul>
              <p className="mt-2">{t('groups.delete.inUseHint')}</p>
            </div>
          ) : confirmingDelete ? (
            <div className="mt-2 space-y-3">
              <p className="text-sm text-slate-700">{t('groups.delete.confirm')}</p>
              <div className="flex gap-3">
                <button
                  onClick={() => setConfirmingDelete(false)}
                  disabled={deleting}
                  className="flex-1 px-4 py-2 border border-slate-300 rounded-lg text-slate-700 hover:bg-slate-50 disabled:opacity-50 touch:min-h-11"
                >
                  {t('common.cancel')}
                </button>
                <button
                  onClick={onDelete}
                  disabled={deleting}
                  className="flex-1 px-4 py-2 bg-red-600 text-white rounded-lg hover:bg-red-700 font-medium disabled:opacity-50 flex items-center justify-center gap-2 touch:min-h-11"
                >
                  {deleting && <Loader2 size={16} className="animate-spin" />}
                  {t('groups.delete.confirmButton')}
                </button>
              </div>
            </div>
          ) : (
            <>
              <p className="mt-1 text-xs text-slate-500">{t('groups.delete.hint')}</p>
              <button
                onClick={() => setConfirmingDelete(true)}
                className="mt-3 px-4 py-2 border border-red-200 rounded-lg text-red-700 hover:bg-red-50 text-sm font-medium flex items-center gap-2 touch:min-h-11"
              >
                <Trash2 size={16} />
                {t('groups.delete.button')}
              </button>
            </>
          )}
          {deleteErrorMessage && (
            <p className="mt-2 text-sm text-red-600 flex items-start gap-2">
              <AlertCircle size={16} className="mt-0.5 flex-shrink-0" />
              <span>{deleteErrorMessage}</span>
            </p>
          )}
        </div>
      )}
    </div>
  );
}
