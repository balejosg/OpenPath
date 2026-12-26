import {
  getBroaderBlockRuleBase,
  getLocalAccessRule,
  getRootDomain,
} from '@openpath/shared/domain';
import type { ApprovalDuration, ApprovalScope, RequestBlockCause } from '@openpath/shared/schemas';
import { useT } from '../../i18n/product-i18n';
import { getLocalApprovalWarning } from '../../lib/local-access-request';
import { ConfirmDialog } from '../ui/ConfirmDialog';
import { DurationOptions } from './DurationOptions';

interface ApproveRequestDialogProps {
  request: {
    domain: string;
    blockCause?: RequestBlockCause | undefined;
    classDurationAvailable?: boolean | undefined;
  };
  title: string;
  intro: string;
  groupLine: string;
  scope: ApprovalScope;
  unblock: boolean;
  duration: ApprovalDuration;
  isLoading: boolean;
  onScopeChange: (scope: ApprovalScope) => void;
  onUnblockChange: (checked: boolean) => void;
  onDurationChange: (duration: ApprovalDuration) => void;
  onClose: () => void;
  onConfirm: () => void | Promise<void>;
}

/** Scope, duration and block lifting of a permission, for new and reviewed requests. */
export function ApproveRequestDialog({
  request,
  title,
  intro,
  groupLine,
  scope,
  unblock,
  duration,
  isLoading,
  onScopeChange,
  onUnblockChange,
  onDurationChange,
  onClose,
  onConfirm,
}: ApproveRequestDialogProps) {
  const t = useT();
  const { blockCause, domain } = request;
  const blockedRule = blockCause?.kind === 'blocked_by_rule' ? blockCause.matchedRule : null;
  const broaderBlockBase = blockedRule ? getBroaderBlockRuleBase(blockedRule, domain) : null;
  const alreadyAllowedRule = blockCause?.kind === 'already_allowed' ? blockCause.matchedRule : null;
  const disabledWhitelistRule =
    blockCause?.kind === 'disabled_in_whitelist' ? blockCause.matchedRule : null;
  const isLocalAccess = getLocalAccessRule(domain) !== null;
  const localWarning = getLocalApprovalWarning(domain, t);

  return (
    <ConfirmDialog
      isOpen
      title={title}
      confirmLabel={t('common.confirm')}
      cancelLabel={t('common.cancel')}
      isLoading={isLoading}
      disableConfirm={blockedRule !== null && !unblock}
      onClose={onClose}
      onConfirm={onConfirm}
    >
      <p className="text-sm text-slate-600">{intro}</p>
      {localWarning ? <p className="text-sm font-medium text-amber-700">{localWarning}</p> : null}
      <p className="text-sm text-slate-600">{groupLine}</p>

      {isLocalAccess ? null : (
        <fieldset className="space-y-2">
          <legend className="text-sm font-medium text-slate-700">
            {t('domainRequests.dialogs.approvalScope')}
          </legend>
          <label className="flex touch:min-h-11 items-center gap-2 text-sm text-slate-700">
            <input
              type="radio"
              name="approval-scope"
              checked={scope === 'host'}
              onChange={() => onScopeChange('host')}
            />
            <span>{t('domainRequests.dialogs.scopeHost', { host: domain })}</span>
          </label>
          <label className="flex touch:min-h-11 items-center gap-2 text-sm text-slate-700">
            <input
              type="radio"
              name="approval-scope"
              checked={scope === 'family'}
              onChange={() => onScopeChange('family')}
            />
            <span>{t('domainRequests.dialogs.scopeFamily', { root: getRootDomain(domain) })}</span>
          </label>
        </fieldset>
      )}

      <DurationOptions
        value={duration}
        classDurationAvailable={request.classDurationAvailable === true}
        permanentOnly={unblock}
        onChange={onDurationChange}
      />

      {blockedRule ? (
        <div className="space-y-2">
          <p className="text-sm text-red-700">
            {t('domainRequests.dialogs.blockedByRuleWarning', { rule: blockedRule })}
          </p>
          {broaderBlockBase ? (
            <p className="text-sm font-medium text-red-700">
              {t('domainRequests.dialogs.broaderBlockWarning', {
                rule: blockedRule,
                base: broaderBlockBase,
                host: domain,
              })}
            </p>
          ) : null}
          <label className="flex touch:min-h-11 items-center gap-2 text-sm text-red-700">
            <input
              type="checkbox"
              checked={unblock}
              onChange={(event) => onUnblockChange(event.target.checked)}
            />
            <span>
              {broaderBlockBase
                ? t('domainRequests.dialogs.blockedByRuleUnblockBroader', {
                    rule: blockedRule,
                    base: broaderBlockBase,
                  })
                : t('domainRequests.dialogs.blockedByRuleUnblock', { rule: blockedRule })}
            </span>
          </label>
        </div>
      ) : null}

      {alreadyAllowedRule ? (
        <p className="text-sm text-amber-700">
          {t('domainRequests.dialogs.alreadyAllowedWarning', { rule: alreadyAllowedRule })}
        </p>
      ) : null}

      {disabledWhitelistRule ? (
        <p className="text-sm text-amber-700">
          {t('domainRequests.dialogs.disabledInWhitelistWarning', { rule: disabledWhitelistRule })}
        </p>
      ) : null}
    </ConfirmDialog>
  );
}
