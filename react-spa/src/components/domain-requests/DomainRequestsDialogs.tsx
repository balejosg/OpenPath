import type { DomainRequestsDialogsModel } from '../../hooks/useDomainRequestsViewModel';
import { useT } from '../../i18n/product-i18n';
import { getRequestDisplayName } from '../../lib/local-access-request';
import { ConfirmDialog, DangerConfirmDialog } from '../ui/ConfirmDialog';
import { ApproveRequestDialog } from './ApproveRequestDialog';

interface DomainRequestsDialogsProps {
  model: DomainRequestsDialogsModel;
}

export function DomainRequestsDialogs({ model }: DomainRequestsDialogsProps) {
  const t = useT();
  const approveRequest = model.approveModal.request;

  return (
    <>
      {model.bulkConfirm ? (
        model.bulkConfirm.mode === 'approve' ? (
          <ConfirmDialog
            isOpen
            title={t('domainRequests.dialogs.approveRequestsTitle')}
            confirmLabel={t('common.confirm')}
            cancelLabel={t('common.cancel')}
            disableConfirm={model.bulkConfirm.requestIds.length === 0}
            onClose={model.onBulkConfirmClose}
            onConfirm={() => {
              void model.onBulkApproveConfirm(model.bulkConfirm?.requestIds ?? []);
            }}
          >
            <p className="text-sm text-slate-600">
              {t('domainRequests.dialogs.approveSelected', {
                count: model.bulkConfirm.requestIds.length,
              })}
            </p>
            <p className="text-xs text-slate-500">
              {t('domainRequests.dialogs.approveOriginalGroups')}
            </p>
            {model.bulkIncludesLocalAccess ? (
              <p className="text-sm font-medium text-amber-700">
                {t('domainRequests.local.bulkWarning')}
              </p>
            ) : null}
          </ConfirmDialog>
        ) : (
          <DangerConfirmDialog
            isOpen
            title={t('domainRequests.dialogs.rejectRequestsTitle')}
            confirmLabel={t('common.confirm')}
            cancelLabel={t('common.cancel')}
            disableConfirm={model.bulkConfirm.requestIds.length === 0}
            onClose={model.onBulkConfirmClose}
            onConfirm={() => {
              void model.onBulkRejectConfirm(
                model.bulkConfirm?.requestIds ?? [],
                model.bulkConfirm?.rejectReason
              );
            }}
          >
            <p className="text-sm text-slate-600">
              {t('domainRequests.dialogs.rejectSelected', {
                count: model.bulkConfirm.requestIds.length,
              })}
            </p>
            {model.bulkConfirm.rejectReason ? (
              <p className="text-xs text-slate-500 break-words">
                {t('domainRequests.dialogs.rejectReason')}{' '}
                <span className="font-medium">{model.bulkConfirm.rejectReason}</span>
              </p>
            ) : (
              <p className="text-xs text-slate-500">
                {t('domainRequests.dialogs.rejectReason')} {t('domainRequests.dialogs.noReason')}
              </p>
            )}
          </DangerConfirmDialog>
        )
      ) : null}

      {model.approveModal.open && approveRequest && (
        <ApproveRequestDialog
          request={approveRequest}
          title={t('domainRequests.dialogs.approveRequestTitle')}
          intro={t('domainRequests.dialogs.approveAccess', {
            domain: getRequestDisplayName(approveRequest.domain, t),
            machine: approveRequest.machineHostname,
          })}
          groupLine={t('domainRequests.dialogs.originalGroup', {
            group: approveRequest.groupName,
          })}
          scope={model.approveScope}
          unblock={model.approveUnblock}
          duration={model.approveDuration}
          isLoading={model.actionsLoading}
          onScopeChange={model.onApproveScopeChange}
          onUnblockChange={model.onApproveUnblockChange}
          onDurationChange={model.onApproveDurationChange}
          onClose={model.onApproveClose}
          onConfirm={model.onApproveConfirm}
        />
      )}

      {model.rejectModal.open && model.rejectModal.request && (
        <DangerConfirmDialog
          isOpen
          title={t('domainRequests.dialogs.rejectRequestTitle')}
          confirmLabel={t('common.confirm')}
          cancelLabel={t('common.cancel')}
          isLoading={model.actionsLoading}
          onClose={model.onRejectClose}
          onConfirm={model.onRejectConfirm}
        >
          <p className="text-sm text-slate-600">
            {t('domainRequests.dialogs.rejectAccess', {
              domain: getRequestDisplayName(model.rejectModal.request.domain, t),
              machine: model.rejectModal.request.machineHostname,
            })}
          </p>

          <div>
            <label className="block text-sm font-medium text-slate-700 mb-1">
              {t('domainRequests.dialogs.rejectionReasonLabel')}
            </label>
            <textarea
              value={model.rejectionReason}
              onChange={(event) => model.onRejectReasonChange(event.target.value)}
              placeholder={t('domainRequests.dialogs.rejectionReasonPlaceholder')}
              rows={3}
              className="w-full px-3 py-2 border border-slate-200 rounded-lg focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-transparent resize-none"
            />
          </div>
        </DangerConfirmDialog>
      )}

      {model.deleteModal.open && model.deleteModal.request && (
        <DangerConfirmDialog
          isOpen
          title={t('domainRequests.dialogs.deleteRequestTitle')}
          confirmLabel={t('domainRequests.table.delete')}
          cancelLabel={t('common.cancel')}
          isLoading={model.actionsLoading}
          onClose={model.onDeleteClose}
          onConfirm={model.onDeleteConfirm}
        >
          <p className="text-sm text-slate-600">
            {t('domainRequests.dialogs.deleteAccess', {
              domain: getRequestDisplayName(model.deleteModal.request.domain, t),
            })}
          </p>
          <p className="text-xs text-slate-500">
            {t('common.dialog.destructiveActionCannotBeUndone')}
          </p>
        </DangerConfirmDialog>
      )}
    </>
  );
}
