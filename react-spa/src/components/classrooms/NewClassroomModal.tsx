import React from 'react';
import { AlertCircle, Loader2 } from 'lucide-react';

import { Modal } from '../ui/Modal';
import { useT } from '../../i18n/product-i18n';
import { GroupSelect } from '../groups/GroupSelect';
import type { GroupLike } from '../groups/GroupLabel';

interface NewClassroomModalProps {
  isOpen: boolean;
  saving: boolean;
  newName: string;
  newGroup: string;
  newError: string;
  groups: readonly GroupLike[];
  onClose: () => void;
  onNameChange: (value: string) => void;
  onGroupChange: (value: string) => void;
  onCreate: () => void;
}

const NewClassroomModal: React.FC<NewClassroomModalProps> = ({
  isOpen,
  saving,
  newName,
  newGroup,
  newError,
  groups,
  onClose,
  onNameChange,
  onGroupChange,
  onCreate,
}) => {
  const t = useT();
  if (!isOpen) return null;

  return (
    <Modal isOpen onClose={onClose} title={t('classrooms.modal.new.title')} className="max-w-md">
      <div className="space-y-4">
        <div>
          <label className="block text-sm font-medium text-slate-700 mb-1">
            {t('classrooms.modal.new.nameLabel')}
          </label>
          <input
            type="text"
            placeholder={t('classrooms.modal.new.namePlaceholder')}
            value={newName}
            onChange={(e) => onNameChange(e.target.value)}
            className={`w-full border rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 focus:border-blue-500 outline-none ${
              newError ? 'border-red-300' : 'border-slate-300'
            }`}
          />
          {newError && (
            <p className="text-red-500 text-xs mt-1 flex items-center gap-1">
              <AlertCircle size={12} /> {newError}
            </p>
          )}
        </div>
        <div>
          <label
            htmlFor="new-classroom-initial-group"
            className="block text-sm font-medium text-slate-700 mb-1"
          >
            {t('classrooms.modal.new.initialGroup')}
          </label>
          <GroupSelect
            id="new-classroom-initial-group"
            value={newGroup}
            onChange={onGroupChange}
            groups={groups}
            includeNoneOption
            noneLabel={t('classrooms.modal.new.noGroup')}
            inactiveBehavior="hide"
            className="w-full border border-slate-300 rounded-lg px-3 py-2 text-sm focus:ring-2 focus:ring-blue-500 focus:border-blue-500 outline-none"
          />
        </div>
        <div className="flex gap-3 pt-2">
          <button
            onClick={onClose}
            disabled={saving}
            className="flex-1 px-4 py-2 border border-slate-300 rounded-lg text-slate-700 hover:bg-slate-50 transition-colors disabled:opacity-50 touch:min-h-11"
          >
            {t('common.cancel')}
          </button>
          <button
            onClick={onCreate}
            disabled={saving}
            className="flex-1 px-4 py-2 bg-blue-600 text-white rounded-lg hover:bg-blue-700 transition-colors font-medium disabled:opacity-50 flex items-center justify-center gap-2 touch:min-h-11"
          >
            {saving && <Loader2 size={16} className="animate-spin" />}
            {t('classrooms.modal.new.create')}
          </button>
        </div>
      </div>
    </Modal>
  );
};

export default NewClassroomModal;
