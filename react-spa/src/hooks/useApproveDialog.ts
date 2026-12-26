import { useEffect, useState } from 'react';
import type { DomainRequest } from '@openpath/api';
import type { ApprovalDuration, ApprovalScope } from '@openpath/shared/schemas';
import { reportError } from '../lib/reportError';
import { DEFAULT_APPROVAL_DURATION } from '../lib/approval-duration';
import { DEFAULT_APPROVAL_SCOPE } from '../lib/approval-scope';
import { getInitialApprovalDuration } from '../lib/local-access-request';
import type { ApproveDomainRequestInput } from './useDomainRequestsData';

/** State of the approve dialog; `approveRequest` decides which procedure it calls. */
export function useApproveDialog(
  approveRequest: (input: ApproveDomainRequestInput) => Promise<unknown>
) {
  const [approveModal, setApproveModal] = useState<{
    open: boolean;
    request: DomainRequest | null;
  }>({ open: false, request: null });
  const [approveScope, setApproveScope] = useState<ApprovalScope>(DEFAULT_APPROVAL_SCOPE);
  const [approveUnblock, setApproveUnblockState] = useState(false);
  const [approveDuration, setApproveDuration] =
    useState<ApprovalDuration>(DEFAULT_APPROVAL_DURATION);

  useEffect(() => {
    if (!approveModal.open) {
      setApproveScope(DEFAULT_APPROVAL_SCOPE);
      setApproveUnblockState(false);
      setApproveDuration(DEFAULT_APPROVAL_DURATION);
    }
  }, [approveModal.open]);

  const openApproveModal = (request: DomainRequest | null) => {
    setApproveModal({ open: true, request });
    setApproveDuration(request ? getInitialApprovalDuration(request) : DEFAULT_APPROVAL_DURATION);
  };

  const setApproveUnblock = (checked: boolean) => {
    setApproveUnblockState(checked);
    // Lifting a block is permanent; undoing that returns to the temporary default.
    if (checked) {
      setApproveDuration(DEFAULT_APPROVAL_DURATION);
    } else if (approveModal.request) {
      setApproveDuration(getInitialApprovalDuration(approveModal.request));
    }
  };

  const handleApprove = async () => {
    if (!approveModal.request) return;
    try {
      await approveRequest({
        id: approveModal.request.id,
        scope: approveScope,
        unblock: approveUnblock,
        duration: approveUnblock ? DEFAULT_APPROVAL_DURATION : approveDuration,
      });
      setApproveModal({ open: false, request: null });
    } catch (err) {
      reportError('Error approving request:', err);
    }
  };

  return {
    approveModal,
    setApproveModal,
    openApproveModal,
    approveScope,
    setApproveScope,
    approveUnblock,
    setApproveUnblock,
    approveDuration,
    setApproveDuration,
    handleApprove,
  };
}
