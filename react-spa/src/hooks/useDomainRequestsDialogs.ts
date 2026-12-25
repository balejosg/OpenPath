import { useEffect, useState } from 'react';
import type { DomainRequest } from '@openpath/api';
import type { ApprovalDuration, ApprovalScope } from '@openpath/shared/schemas';
import { reportError } from '../lib/reportError';
import { DEFAULT_APPROVAL_DURATION } from '../lib/approval-duration';
import { DEFAULT_APPROVAL_SCOPE } from '../lib/approval-scope';
import { getInitialApprovalDuration } from '../lib/local-access-request';

interface RequestModalState {
  open: boolean;
  request: DomainRequest | null;
}

interface UseDomainRequestsDialogsOptions {
  approveRequest: (input: {
    id: string;
    scope: ApprovalScope;
    unblock: boolean;
    duration: ApprovalDuration;
  }) => Promise<unknown>;
  rejectRequest: (input: { id: string; reason?: string }) => Promise<unknown>;
  deleteRequest: (id: string) => Promise<unknown>;
}

export function useDomainRequestsDialogs({
  approveRequest,
  rejectRequest,
  deleteRequest,
}: UseDomainRequestsDialogsOptions) {
  const [approveModal, setApproveModal] = useState<RequestModalState>({
    open: false,
    request: null,
  });
  const [approveScope, setApproveScope] = useState<ApprovalScope>(DEFAULT_APPROVAL_SCOPE);
  const [approveUnblock, setApproveUnblockState] = useState(false);
  const [approveDuration, setApproveDuration] =
    useState<ApprovalDuration>(DEFAULT_APPROVAL_DURATION);
  const [rejectModal, setRejectModal] = useState<RequestModalState>({
    open: false,
    request: null,
  });
  const [deleteModal, setDeleteModal] = useState<RequestModalState>({
    open: false,
    request: null,
  });
  const [rejectionReason, setRejectionReason] = useState('');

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

  const handleReject = async () => {
    if (!rejectModal.request) return;
    try {
      await rejectRequest({
        id: rejectModal.request.id,
        reason: rejectionReason || undefined,
      });
      setRejectModal({ open: false, request: null });
      setRejectionReason('');
    } catch (err) {
      reportError('Error rejecting request:', err);
    }
  };

  const handleDelete = async () => {
    if (!deleteModal.request) return;
    try {
      await deleteRequest(deleteModal.request.id);
      setDeleteModal({ open: false, request: null });
    } catch (err) {
      reportError('Error deleting request:', err);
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
    rejectModal,
    setRejectModal,
    deleteModal,
    setDeleteModal,
    rejectionReason,
    setRejectionReason,
    handleApprove,
    handleReject,
    handleDelete,
  };
}
