import React from 'react';
import { AlertCircle, Trash2 } from 'lucide-react';

import { Button } from '../ui/Button';
import { Modal } from '../ui/Modal';
import { useT } from '../../i18n/product-i18n';

export type BulkRemovalAction = 'decommission' | 'forget';

export interface DeleteClassroomDialogProps {
  isOpen: boolean;
  classroomName: string;
  machineCount: number;
  isAdmin: boolean;
  deleting: boolean;
  bulkAction: BulkRemovalAction | null;
  errorMessage?: string | null;
  onClose: () => void;
  onDelete: () => void | Promise<void>;
  onDecommissionAll: () => void | Promise<void>;
  onForgetAll: () => void | Promise<void>;
}

const DeleteClassroomDialog: React.FC<DeleteClassroomDialogProps> = ({
  isOpen,
  classroomName,
  machineCount,
  isAdmin,
  deleting,
  bulkAction,
  errorMessage = null,
  onClose,
  onDelete,
  onDecommissionAll,
  onForgetAll,
}) => {
  const t = useT();
  const hasMachines = machineCount > 0;
  const busy = deleting || bulkAction !== null;

  const handleClose = () => {
    if (busy) return;
    onClose();
  };

  return (
    <Modal
      isOpen={isOpen}
      title={t('classrooms.dialog.deleteClassroom.title')}
      onClose={handleClose}
      className="max-w-md"
    >
      <div className="space-y-4">
        <div className="text-center">
          <div className="w-12 h-12 bg-red-100 rounded-full flex items-center justify-center mx-auto mb-4">
            <Trash2 className="text-red-600" size={24} />
          </div>

          {!hasMachines ? (
            <>
              <p className="text-sm text-slate-600">
                {t('classrooms.dialog.deleteClassroom.body', { classroomName })}
              </p>
              <p className="text-xs text-slate-500 mt-1">
                {t('common.dialog.destructiveActionCannotBeUndone')}
              </p>
            </>
          ) : isAdmin ? (
            <p className="text-sm text-slate-600">
              {t('classrooms.dialog.deleteClassroom.bodyWithMachines', {
                count: machineCount,
              })}
            </p>
          ) : (
            <p className="text-sm text-slate-600">
              {t('classrooms.dialog.deleteClassroom.teacherWithMachines', {
                count: machineCount,
              })}
            </p>
          )}
        </div>

        {errorMessage ? (
          <p className="text-red-600 text-sm flex items-start gap-2" role="alert">
            <AlertCircle size={16} className="mt-0.5 flex-shrink-0" />
            <span>{errorMessage}</span>
          </p>
        ) : null}

        {!hasMachines ? (
          <div className="flex gap-3 pt-2">
            <Button variant="outline" className="flex-1" onClick={handleClose} disabled={busy}>
              {t('common.cancel')}
            </Button>
            <Button
              variant="danger"
              className="flex-1"
              onClick={() => void onDelete()}
              isLoading={deleting}
              disabled={busy}
            >
              {t('common.delete')}
            </Button>
          </div>
        ) : isAdmin ? (
          <div className="space-y-3 pt-2">
            <div>
              <Button
                variant="danger"
                className="w-full"
                onClick={() => void onDecommissionAll()}
                isLoading={bulkAction === 'decommission'}
                disabled={busy}
              >
                {t('classrooms.dialog.deleteClassroom.decommissionAll', { count: machineCount })}
              </Button>
              <p className="text-xs text-slate-500 mt-1">
                {t('classrooms.dialog.deleteClassroom.decommissionAllHint')}
              </p>
            </div>
            <div>
              <Button
                variant="outline"
                className="w-full"
                onClick={() => void onForgetAll()}
                isLoading={bulkAction === 'forget'}
                disabled={busy}
              >
                {t('classrooms.dialog.deleteClassroom.forgetAll', { count: machineCount })}
              </Button>
              <p className="text-xs text-slate-500 mt-1">
                {t('classrooms.dialog.deleteClassroom.forgetAllHint')}
              </p>
            </div>
            <Button variant="ghost" className="w-full" onClick={handleClose} disabled={busy}>
              {t('common.cancel')}
            </Button>
          </div>
        ) : (
          <div className="pt-2">
            <Button variant="outline" className="w-full" onClick={handleClose} disabled={busy}>
              {t('common.close')}
            </Button>
          </div>
        )}
      </div>
    </Modal>
  );
};

export default DeleteClassroomDialog;
