import type { RequestHistoryActions } from '../../hooks/useRequestHistoryActions';
import { useT } from '../../i18n/product-i18n';
import { getRequestDisplayName } from '../../lib/local-access-request';
import { ConfirmDialog, DangerConfirmDialog } from '../ui/ConfirmDialog';
import { ApproveRequestDialog } from './ApproveRequestDialog';
import { DurationOptions } from './DurationOptions';

/** More than this and the list says how many are left. */
const MAX_LISTED_DEPENDENTS = 5;

interface RequestHistoryDialogsProps {
  actions: RequestHistoryActions;
  getGroupName: (groupId: string) => string;
}

export function RequestHistoryDialogs({ actions, getGroupName }: RequestHistoryDialogsProps) {
  const t = useT();
  const { approval, revokeDialog, durationDialog, clearCount } = actions;
  const approveRequest = approval.approveModal.request;

  const listDependents = (dependents: string[]) => {
    const names = dependents
      .slice(0, MAX_LISTED_DEPENDENTS)
      .map((domain) => getRequestDisplayName(domain, t))
      .join(', ');
    const rest = dependents.length - MAX_LISTED_DEPENDENTS;
    return rest > 0
      ? t('domainRequests.history.broader.dependentsMore', { domains: names, count: rest })
      : t('domainRequests.history.broader.dependents', { domains: names });
  };

  return (
    <>
      {approval.approveModal.open && approveRequest ? (
        <ApproveRequestDialog
          request={approveRequest}
          title={t('domainRequests.history.allow.title')}
          intro={t('domainRequests.history.allow.intro', {
            domain: getRequestDisplayName(approveRequest.domain, t),
          })}
          groupLine={t('domainRequests.history.group', {
            group: getGroupName(approveRequest.groupId),
          })}
          scope={approval.approveScope}
          unblock={approval.approveUnblock}
          duration={approval.approveDuration}
          isLoading={actions.actionsLoading}
          onScopeChange={approval.setApproveScope}
          onUnblockChange={approval.setApproveUnblock}
          onDurationChange={approval.setApproveDuration}
          onClose={() => approval.setApproveModal({ open: false, request: null })}
          onConfirm={() => void approval.handleApprove()}
        />
      ) : null}

      {revokeDialog ? (
        <DangerConfirmDialog
          isOpen
          title={t('domainRequests.history.revoke.title', {
            domain: getRequestDisplayName(revokeDialog.row.domain, t),
          })}
          confirmLabel={t('domainRequests.history.revoke.action')}
          cancelLabel={t('common.cancel')}
          isLoading={actions.actionsLoading}
          onClose={actions.closeRevoke}
          onConfirm={() => void actions.confirmRevoke()}
        >
          <p className="break-words text-sm text-slate-600">
            {t('domainRequests.history.broader.intro', {
              rule: revokeDialog.rule,
              domain: revokeDialog.row.domain,
              group: getGroupName(revokeDialog.row.groupId),
            })}
          </p>
          {revokeDialog.dependents.length > 0 ? (
            <p className="break-words text-sm font-medium text-amber-700">
              {listDependents(revokeDialog.dependents)}
            </p>
          ) : null}
          <fieldset className="space-y-2">
            <legend className="sr-only">{t('domainRequests.history.revoke.modeLegend')}</legend>
            {(['remove_rules', 'block_host'] as const).map((mode) => {
              const rules = revokeDialog.row.latest.access?.rules ?? [];
              return (
                <label
                  key={mode}
                  className="flex min-h-11 sm:min-h-0 touch:min-h-11 items-center gap-2 text-sm text-slate-700"
                >
                  <input
                    type="radio"
                    name="revoke-mode"
                    value={mode}
                    checked={revokeDialog.mode === mode}
                    onChange={() => actions.setRevokeMode(mode)}
                  />
                  <span className="break-all">
                    {mode === 'block_host'
                      ? t('domainRequests.history.revoke.blockHost', {
                          domain: revokeDialog.row.domain,
                        })
                      : rules.length > 1
                        ? t('domainRequests.history.revoke.removeRules', {
                            rules: rules.join(', '),
                          })
                        : t('domainRequests.history.revoke.removeRule', {
                            rule: revokeDialog.rule,
                          })}
                  </span>
                </label>
              );
            })}
          </fieldset>
        </DangerConfirmDialog>
      ) : null}

      {durationDialog ? (
        <ConfirmDialog
          isOpen
          title={t('domainRequests.history.duration.title', {
            domain: getRequestDisplayName(durationDialog.row.domain, t),
          })}
          confirmLabel={t('common.confirm')}
          cancelLabel={t('common.cancel')}
          isLoading={actions.actionsLoading}
          onClose={actions.closeDuration}
          onConfirm={() => void actions.confirmDuration()}
        >
          {durationDialog.rule ? (
            <p className="break-words text-sm font-medium text-amber-700">
              {t('domainRequests.history.duration.broader', { rule: durationDialog.rule })}{' '}
              {durationDialog.dependents.length > 0
                ? listDependents(durationDialog.dependents)
                : null}
            </p>
          ) : null}
          <DurationOptions
            value={durationDialog.duration}
            classDurationAvailable={durationDialog.row.latest.classDurationAvailable === true}
            onChange={actions.setDuration}
          />
        </ConfirmDialog>
      ) : null}

      {clearCount !== null ? (
        <DangerConfirmDialog
          isOpen
          title={t('domainRequests.history.clear.title')}
          confirmLabel={t('domainRequests.history.clear.confirm')}
          cancelLabel={t('common.cancel')}
          isLoading={actions.actionsLoading}
          onClose={actions.closeClear}
          onConfirm={() => void actions.confirmClear()}
        >
          <p className="text-sm text-slate-600">
            {clearCount === 1
              ? t('domainRequests.history.clear.bodyOne')
              : t('domainRequests.history.clear.body', { count: clearCount })}
          </p>
          <p className="text-xs text-slate-500">
            {t('common.dialog.destructiveActionCannotBeUndone')}
          </p>
        </DangerConfirmDialog>
      ) : null}
    </>
  );
}
