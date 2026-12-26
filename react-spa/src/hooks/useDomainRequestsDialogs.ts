import { useState } from 'react';
import type { DomainRequest } from '@openpath/api';
import { reportError } from '../lib/reportError';
import { useApproveDialog } from './useApproveDialog';
import type { ApproveDomainRequestInput } from './useDomainRequestsData';

interface RequestModalState {
  open: boolean;
  request: DomainRequest | null;
}

interface UseDomainRequestsDialogsOptions {
  approveRequest: (input: ApproveDomainRequestInput) => Promise<unknown>;
  rejectRequest: (input: { id: string; reason?: string }) => Promise<unknown>;
  deleteRequest: (id: string) => Promise<unknown>;
}

export function useDomainRequestsDialogs({
  approveRequest,
  rejectRequest,
  deleteRequest,
}: UseDomainRequestsDialogsOptions) {
  const approval = useApproveDialog(approveRequest);
  const [rejectModal, setRejectModal] = useState<RequestModalState>({
    open: false,
    request: null,
  });
  const [deleteModal, setDeleteModal] = useState<RequestModalState>({
    open: false,
    request: null,
  });
  const [rejectionReason, setRejectionReason] = useState('');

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
    ...approval,
    rejectModal,
    setRejectModal,
    deleteModal,
    setDeleteModal,
    rejectionReason,
    setRejectionReason,
    handleReject,
    handleDelete,
  };
}
