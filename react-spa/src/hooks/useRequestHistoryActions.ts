import { useState } from 'react';
import type { ApprovalDuration, RevokeAccessMode } from '@openpath/shared/schemas';
import { useT } from '../i18n/product-i18n';
import { getRequestDisplayName } from '../lib/local-access-request';
import { reportError } from '../lib/reportError';
import {
  CLEAR_HISTORY_CHUNK_SIZE,
  getAccessBlockCause,
  getBroaderRules,
  getCurrentDuration,
  getRequestIds,
  getRuleDependents,
  toChunks,
  type HistoryRow,
} from '../lib/request-history';
import { useApproveDialog } from './useApproveDialog';
import type { useRequestHistoryData } from './useRequestHistoryData';

export interface HistoryNotifier {
  success: (message: string, undoAction?: () => void) => void;
  error: (message: string) => void;
}

interface UseRequestHistoryActionsOptions {
  data: ReturnType<typeof useRequestHistoryData>;
  rows: HistoryRow[];
  notify: HistoryNotifier;
  onCleared: () => void;
}

export function useRequestHistoryActions({
  data,
  rows,
  notify,
  onCleared,
}: UseRequestHistoryActionsOptions) {
  const t = useT();
  const [busyKey, setBusyKey] = useState<string | null>(null);
  const [revokeDialog, setRevokeDialog] = useState<{
    row: HistoryRow;
    rule: string;
    dependents: string[];
    mode: RevokeAccessMode;
  } | null>(null);
  const [durationDialog, setDurationDialog] = useState<{
    row: HistoryRow;
    rule: string | null;
    dependents: string[];
    duration: ApprovalDuration;
  } | null>(null);
  const [clearIds, setClearIds] = useState<string[] | null>(null);
  const [clearing, setClearing] = useState(false);

  const nameOf = (domain: string) => getRequestDisplayName(domain, t);

  const fail = (message: string, error: unknown) => {
    reportError(message, error);
    notify.error(message);
  };

  const approval = useApproveDialog(async (input) => {
    const domain = nameOf(approval.approveModal.request?.domain ?? '');
    try {
      await data.allowRequest(input);
    } catch (error) {
      notify.error(t('domainRequests.history.error.allow', { domain }));
      throw error;
    }
    notify.success(t('domainRequests.history.allow.done', { domain }));
  });

  const openAllow = (row: HistoryRow) => {
    const blockCause = getAccessBlockCause(row.latest.access);
    // The block cause of the request is from when it was made; only today's counts.
    const request = { ...row.latest };
    delete request.blockCause;
    approval.openApproveModal({ ...request, ...(blockCause ? { blockCause } : {}) });
  };

  const revoke = async (row: HistoryRow, mode: RevokeAccessMode) => {
    const { id } = row.latest;
    const domain = nameOf(row.domain);
    setBusyKey(row.key);
    try {
      const { undo } = await data.revokeAccess({ id, mode });
      setRevokeDialog(null);
      notify.success(t('domainRequests.history.revoke.done', { domain }), () => {
        void data.restoreAccess({ id, undo }).then(
          ({ restored }) => {
            if (restored) {
              notify.success(t('domainRequests.history.undo.done', { domain }));
            } else {
              notify.error(t('domainRequests.history.undo.notRestored'));
            }
          },
          (error: unknown) => fail(t('domainRequests.history.error.restore', { domain }), error)
        );
      });
    } catch (error) {
      fail(t('domainRequests.history.error.revoke', { domain }), error);
    } finally {
      setBusyKey(null);
    }
  };

  const openRevoke = (row: HistoryRow) => {
    const broader = getBroaderRules(row.latest.access?.rules ?? [], row.domain);
    if (broader.length === 0) {
      void revoke(row, 'remove_rules');
      return;
    }
    const dependents = getRuleDependents(rows, row, broader);
    setRevokeDialog({
      row,
      rule: broader[0],
      dependents,
      mode: dependents.length > 0 ? 'block_host' : 'remove_rules',
    });
  };

  const openDuration = (row: HistoryRow) => {
    const { access, classDurationAvailable } = row.latest;
    if (!access) return;
    const broader = getBroaderRules(access.rules, row.domain);
    setDurationDialog({
      row,
      rule: broader[0] ?? null,
      dependents: getRuleDependents(rows, row, broader),
      duration: getCurrentDuration(access, classDurationAvailable === true),
    });
  };

  const confirmDuration = async () => {
    if (!durationDialog) return;
    const { row, duration } = durationDialog;
    const domain = nameOf(row.domain);
    try {
      await data.setRequestDuration({ id: row.latest.id, duration });
      setDurationDialog(null);
      notify.success(t('domainRequests.history.duration.done', { domain }));
    } catch (error) {
      fail(t('domainRequests.history.error.duration', { domain }), error);
    }
  };

  const confirmClear = async () => {
    if (!clearIds) return;
    const total = clearIds.length;
    let deleted = 0;
    let sent = 0;
    setClearing(true);
    try {
      // One after another: the server caps both the ids and the body of a call.
      for (const ids of toChunks(clearIds, CLEAR_HISTORY_CHUNK_SIZE)) {
        deleted += (await data.clearRequests({ ids })).deleted;
        sent += ids.length;
      }
      setClearIds(null);
      onCleared();
      notify.success(t('domainRequests.history.clear.done', { count: deleted }));
    } catch (error) {
      // The dialog stays open with what is left, so confirming again retries only that.
      setClearIds(clearIds.slice(sent));
      fail(t('domainRequests.history.clear.partial', { deleted, total }), error);
    } finally {
      setClearing(false);
    }
  };

  return {
    busyKey,
    actionsLoading: data.actionsLoading || clearing,
    approval,
    openAllow,
    openRevoke,
    revokeDialog,
    setRevokeMode: (mode: RevokeAccessMode) =>
      setRevokeDialog((dialog) => (dialog ? { ...dialog, mode } : dialog)),
    confirmRevoke: async () => {
      if (revokeDialog) await revoke(revokeDialog.row, revokeDialog.mode);
    },
    closeRevoke: () => setRevokeDialog(null),
    openDuration,
    durationDialog,
    setDuration: (duration: ApprovalDuration) =>
      setDurationDialog((dialog) => (dialog ? { ...dialog, duration } : dialog)),
    confirmDuration,
    closeDuration: () => setDurationDialog(null),
    openClear: (targets: readonly HistoryRow[]) => setClearIds(getRequestIds(targets)),
    clearCount: clearIds?.length ?? null,
    confirmClear,
    closeClear: () => setClearIds(null),
  };
}

export type RequestHistoryActions = ReturnType<typeof useRequestHistoryActions>;
