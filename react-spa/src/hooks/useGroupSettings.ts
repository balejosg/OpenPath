import { useState } from 'react';
import type { GroupVisibility } from '@openpath/shared';
import { reportError } from '../lib/reportError';
import { getTrpcErrorCode, resolveTrpcErrorMessage } from '../lib/error-utils';
import { trpc } from '../lib/trpc';
import { useT } from '../i18n/product-i18n';
import { useAllowedGroups } from './useAllowedGroups';

export type GroupDeletionStatus = Awaited<ReturnType<typeof trpc.groups.deletionStatus.query>>;
export type GroupUsage = GroupDeletionStatus['usages'][number];

/**
 * Deletion state for the settings drawer. `unavailable` hides the delete
 * section (status could not be loaded, e.g. an older backend).
 */
export type GroupDeletionState =
  | { kind: 'idle' }
  | { kind: 'loading' }
  | { kind: 'unavailable' }
  | { kind: 'ready'; canDelete: boolean; usages: GroupUsage[] };

export type GroupDeleteError = 'in-use' | 'forbidden' | 'failed';

export interface GroupSettingsMetadata {
  /** Immutable technical identifier; only displayName can be edited. */
  slug: string;
  displayName: string;
  status: 'Active' | 'Inactive';
  visibility: GroupVisibility;
}

interface UseGroupSettingsOptions {
  groupId: string;
  active: boolean;
  onDeleted?: () => void;
}

export function useGroupSettings({ groupId, active, onDeleted }: UseGroupSettingsOptions) {
  const t = useT();
  const { groupById, refetch } = useAllowedGroups();
  const [isOpen, setIsOpen] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [description, setDescription] = useState('');
  const [status, setStatus] = useState<'Active' | 'Inactive'>('Active');
  const [visibility, setVisibility] = useState<GroupVisibility>('private');
  const [deletion, setDeletion] = useState<GroupDeletionState>({ kind: 'idle' });
  const [deleting, setDeleting] = useState(false);
  const [deleteError, setDeleteError] = useState<GroupDeleteError | null>(null);

  const loadDeletionStatus = async () => {
    setDeletion({ kind: 'loading' });
    try {
      const status = await trpc.groups.deletionStatus.query({ id: groupId });
      setDeletion({ kind: 'ready', canDelete: status.canDelete, usages: status.usages });
    } catch (err) {
      reportError('Failed to load group deletion status:', err);
      setDeletion({ kind: 'unavailable' });
    }
  };

  const group = active ? groupById.get(groupId) : undefined;
  const metadata: GroupSettingsMetadata | null = group
    ? {
        slug: group.name,
        displayName: group.displayName || group.name,
        status: group.enabled ? 'Active' : 'Inactive',
        visibility: (group.visibility as GroupVisibility | undefined) ?? 'private',
      }
    : null;

  const open = () => {
    if (!metadata) return;
    setDescription(metadata.displayName);
    setStatus(metadata.status);
    setVisibility(metadata.visibility);
    setError(null);
    setDeleteError(null);
    setIsOpen(true);
    void loadDeletionStatus();
  };

  const close = () => {
    setError(null);
    setIsOpen(false);
  };

  const save = async () => {
    try {
      setSaving(true);
      setError(null);
      await trpc.groups.update.mutate({
        id: groupId,
        displayName: description,
        enabled: status === 'Active',
        visibility,
      });
      await refetch();
      setIsOpen(false);
    } catch (err) {
      reportError('Failed to update group:', err);
      setError(
        resolveTrpcErrorMessage(err, {
          badRequest: t('groups.configureModal.error.badRequest'),
          forbidden: t('groups.configureModal.error.forbidden'),
          fallback: t('groups.configureModal.error.failed'),
        })
      );
    } finally {
      setSaving(false);
    }
  };

  const deleteGroup = async () => {
    try {
      setDeleting(true);
      setDeleteError(null);
      await trpc.groups.delete.mutate({ id: groupId });
      setIsOpen(false);
      await refetch();
      onDeleted?.();
    } catch (err) {
      reportError('Failed to delete group:', err);
      const code = getTrpcErrorCode(err);
      if (code === 'CONFLICT') {
        setDeleteError('in-use');
        // Someone started using the group meanwhile: show where.
        void loadDeletionStatus();
      } else if (code === 'FORBIDDEN') {
        setDeleteError('forbidden');
      } else {
        setDeleteError('failed');
      }
    } finally {
      setDeleting(false);
    }
  };

  return {
    metadata,
    isOpen,
    open,
    close,
    saving,
    error,
    description,
    status,
    visibility,
    setDescription,
    setStatus,
    setVisibility,
    save,
    deletion,
    deleting,
    deleteError,
    deleteGroup,
  };
}
