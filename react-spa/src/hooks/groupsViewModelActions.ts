import { isDuplicateError, resolveTrpcErrorMessage } from '../lib/error-utils';
import { useT } from '../i18n/product-i18n';
import { reportError } from '../lib/reportError';
import { trpc } from '../lib/trpc';
import { sanitizeSlug } from '@openpath/shared/slug';
import type { useGroupsViewModelState } from './groupsViewModelState';
import type { useGroupsViewModelData } from './groupsViewModelData';

type GroupsViewModelState = ReturnType<typeof useGroupsViewModelState>;
type GroupsViewModelData = ReturnType<typeof useGroupsViewModelData>;

interface UseGroupsViewModelActionsOptions {
  state: GroupsViewModelState;
  data: GroupsViewModelData;
  onNavigateToRules: (group: { id: string; name: string; readOnly?: boolean }) => void;
}

const MAX_SLUG_ATTEMPTS = 20;

/**
 * Creates a group whose internal identifier (slug) is derived from its name.
 * Identifiers are unique across the instance, so on a collision retry with
 * "-2", "-3", ... instead of asking the user to invent another identifier.
 */
async function createGroupWithAvailableSlug(baseSlug: string, displayName: string) {
  let lastError: unknown;
  for (let attempt = 1; attempt <= MAX_SLUG_ATTEMPTS; attempt += 1) {
    const name = attempt === 1 ? baseSlug : `${baseSlug}-${String(attempt)}`;
    try {
      return await trpc.groups.create.mutate({ name, displayName });
    } catch (err) {
      if (!isDuplicateError(err)) throw err;
      lastError = err;
    }
  }
  throw lastError;
}

export function useGroupsViewModelActions({
  state,
  data,
  onNavigateToRules,
}: UseGroupsViewModelActionsOptions) {
  const t = useT();

  const buildDefaultCloneDisplayName = (displayName: string, name: string) =>
    t('groups.cloneModal.defaultName', { name: displayName || name });

  const handleCreateGroup = async () => {
    if (!state.newGroupName.trim()) {
      state.setNewGroupError(t('groups.createModal.error.nameRequired'));
      return;
    }

    const displayName = state.newGroupName.trim();
    // The internal identifier is derived from the name; users never type it.
    const slug =
      sanitizeSlug(displayName, { maxLength: 90, allowUnderscore: true }) ||
      `group-${Date.now().toString(36)}`;

    try {
      state.setSaving(true);
      state.setNewGroupError('');
      await createGroupWithAvailableSlug(slug, displayName);
      await data.refetchGroups();
      state.setNewGroupName('');
      state.setShowNewModal(false);
    } catch (err) {
      reportError('Failed to create group:', err);
      state.setNewGroupError(
        resolveTrpcErrorMessage(err, {
          badRequest: t('groups.createModal.error.badRequest'),
          forbidden: t('groups.createModal.error.forbidden'),
          fallback: t('groups.createModal.error.fallback'),
        })
      );
    } finally {
      state.setSaving(false);
    }
  };

  const handleCloneGroup = async () => {
    if (!state.cloneSource) return;

    const trimmedDisplayName = state.cloneDisplayName.trim();
    const displayName =
      trimmedDisplayName ||
      buildDefaultCloneDisplayName(state.cloneSource.displayName, state.cloneSource.name);
    const sanitizedName = sanitizeSlug(displayName, { maxLength: 100, allowUnderscore: true });

    try {
      state.setSaving(true);
      state.setCloneError('');

      const result = await trpc.groups.clone.mutate({
        sourceGroupId: state.cloneSource.id,
        name: sanitizedName || undefined,
        displayName,
      });

      await data.refetchGroups();
      state.setActiveView('my');
      state.setShowCloneModal(false);
      state.setCloneSource(null);

      onNavigateToRules({
        id: result.id,
        name: displayName || result.name,
      });
    } catch (err) {
      reportError('Failed to clone group:', err);
      state.setCloneError(
        resolveTrpcErrorMessage(err, {
          conflict: t('groups.cloneModal.error.conflict'),
          forbidden: t('groups.cloneModal.error.forbidden'),
          fallback: t('groups.cloneModal.error.fallback'),
        })
      );
    } finally {
      state.setSaving(false);
    }
  };

  const openNewModal = () => {
    state.setNewGroupName('');
    state.setNewGroupError('');
    state.setShowNewModal(true);
  };

  const closeNewModal = () => {
    state.setShowNewModal(false);
  };

  const openCloneModal = (groupId: string) => {
    const isSource = (candidate: { id: string }) => candidate.id === groupId;
    const group = data.allowedGroups.find(isSource) ?? data.libraryGroups.find(isSource);
    if (!group) return;

    state.setCloneSource(group);
    state.setCloneDisplayName(buildDefaultCloneDisplayName(group.displayName, group.name));
    state.setCloneError('');
    state.setShowCloneModal(true);
  };

  const closeCloneModal = () => {
    state.setShowCloneModal(false);
    state.setCloneSource(null);
    state.setCloneError('');
  };

  const handleNewGroupNameChange = (value: string) => {
    state.setNewGroupName(value);
    if (state.newGroupError) state.setNewGroupError('');
  };

  const handleCloneDisplayNameChange = (value: string) => {
    state.setCloneDisplayName(value);
    if (state.cloneError) state.setCloneError('');
  };

  return {
    handleCreateGroup,
    handleCloneGroup,
    openNewModal,
    closeNewModal,
    openCloneModal,
    closeCloneModal,
    handleNewGroupNameChange,
    handleCloneDisplayNameChange,
  };
}
