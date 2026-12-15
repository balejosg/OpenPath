import { useEffect } from 'react';
import { isAdmin, isTeacher } from '../lib/auth';
import { useGroupsViewModelActions } from './groupsViewModelActions';
import { useGroupsViewModelData } from './groupsViewModelData';
import { useGroupsViewModelState } from './groupsViewModelState';

export type {
  AllowedGroup,
  GroupCardViewModel,
  GroupsActiveView,
  LibraryGroup,
} from './groupsViewModel.types';

interface UseGroupsViewModelOptions {
  onNavigateToRules: (group: { id: string; name: string; readOnly?: boolean }) => void;
}

export function useGroupsViewModel({ onNavigateToRules }: UseGroupsViewModelOptions) {
  const state = useGroupsViewModelState();

  const admin = isAdmin();
  const teacherCanCreateGroups = isTeacher();
  const canCreateGroups = admin || teacherCanCreateGroups;
  const data = useGroupsViewModelData(state.activeView, admin);

  useEffect(() => {
    if (!admin || state.hasUserSelectedView || data.isLoading) return;

    const nextView = data.ownGroups.length > 0 ? 'my' : 'all';
    if (state.activeView !== nextView) {
      state.setActiveViewFromDefault(nextView);
    }
  }, [
    admin,
    state.hasUserSelectedView,
    state.activeView,
    state.setActiveViewFromDefault,
    data.isLoading,
    data.ownGroups.length,
  ]);

  const actions = useGroupsViewModelActions({
    state,
    data,
    onNavigateToRules,
  });

  return {
    activeView: state.activeView,
    setActiveView: state.setActiveView,
    admin,
    teacherCanCreateGroups,
    canCreateGroups,
    myGroupCount: data.myGroupCount,
    allGroupCount: data.allGroupCount,
    groups: data.groups,
    loading: data.loading,
    error: data.error,
    refetchActiveView: data.refetchActiveView,
    showNewModal: state.showNewModal,
    showCloneModal: state.showCloneModal,
    selectedGroup: state.selectedGroup,
    cloneSource: state.cloneSource,
    newGroupName: state.newGroupName,
    setNewGroupName: state.setNewGroupName,
    newGroupError: state.newGroupError,
    cloneDisplayName: state.cloneDisplayName,
    setCloneDisplayName: state.setCloneDisplayName,
    cloneError: state.cloneError,
    saving: state.saving,
    ...actions,
  };
}
