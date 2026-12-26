import { AlertCircle, Loader2 } from 'lucide-react';
import type { LibraryGroup } from '../../hooks/useGroupsViewModel';
import { Modal } from '../ui/Modal';
import { useT } from '../../i18n/product-i18n';

interface CloneGroupModalProps {
  isOpen: boolean;
  cloneSource: LibraryGroup | null;
  saving: boolean;
  displayName: string;
  error: string;
  onClose: () => void;
  onDisplayNameChange: (value: string) => void;
  onClone: () => void;
}

export function CloneGroupModal({
  isOpen,
  cloneSource,
  saving,
  displayName,
  error,
  onClose,
  onDisplayNameChange,
  onClone,
}: CloneGroupModalProps) {
  const t = useT();
  if (!cloneSource) return null;

  return (
    <Modal
      isOpen={isOpen}
      onClose={onClose}
      title={t('groups.cloneModal.title', { name: cloneSource.displayName || cloneSource.name })}
      className="max-w-md"
    >
      <div className="space-y-4">
        <div>
          <label
            htmlFor="clone-group-name"
            className="block text-sm font-medium text-slate-700 mb-1"
          >
            {t('groups.cloneModal.nameLabel')}
          </label>
          <input
            id="clone-group-name"
            type="text"
            placeholder={t('groups.cloneModal.namePlaceholder')}
            value={displayName}
            onChange={(event) => onDisplayNameChange(event.target.value)}
            className="w-full border border-slate-300 rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 outline-none"
          />
        </div>

        {error && (
          <p className="text-sm text-red-600 flex items-start gap-2">
            <AlertCircle size={16} className="mt-0.5 flex-shrink-0" />
            <span>{error}</span>
          </p>
        )}

        <div className="flex gap-3 pt-2">
          <button
            onClick={onClose}
            disabled={saving}
            className="flex-1 px-4 py-2 border border-slate-300 rounded-lg text-slate-700 hover:bg-slate-50 disabled:opacity-50 touch:min-h-11"
          >
            {t('common.cancel')}
          </button>
          <button
            onClick={onClone}
            disabled={saving}
            className="flex-1 px-4 py-2 bg-blue-600 text-white rounded-lg hover:bg-blue-700 font-medium disabled:opacity-50 flex items-center justify-center gap-2 touch:min-h-11"
          >
            {saving && <Loader2 size={16} className="animate-spin" />}
            {t('common.clone')}
          </button>
        </div>
      </div>
    </Modal>
  );
}
