import { useCallback, useState } from 'react';
import type { AllowedGroup, GroupsActiveView, LibraryGroup } from './groupsViewModel.types';

export function useGroupsViewModelState() {
  const [activeView, setActiveViewState] = useState<GroupsActiveView>('my');
  const [hasUserSelectedView, setHasUserSelectedView] = useState(false);
  const setActiveView = useCallback((view: GroupsActiveView) => {
    setHasUserSelectedView(true);
    setActiveViewState(view);
  }, []);
  const setActiveViewFromDefault = useCallback((view: GroupsActiveView) => {
    setActiveViewState(view);
  }, []);
  const [showNewModal, setShowNewModal] = useState(false);
  const [showCloneModal, setShowCloneModal] = useState(false);
  const [selectedGroup, setSelectedGroup] = useState<AllowedGroup | null>(null);
  const [cloneSource, setCloneSource] = useState<LibraryGroup | null>(null);
  const [newGroupName, setNewGroupName] = useState('');
  const [newGroupError, setNewGroupError] = useState('');
  const [cloneDisplayName, setCloneDisplayName] = useState('');
  const [cloneError, setCloneError] = useState('');
  const [saving, setSaving] = useState(false);

  return {
    activeView,
    hasUserSelectedView,
    setActiveView,
    setActiveViewFromDefault,
    showNewModal,
    setShowNewModal,
    showCloneModal,
    setShowCloneModal,
    selectedGroup,
    setSelectedGroup,
    cloneSource,
    setCloneSource,
    newGroupName,
    setNewGroupName,
    newGroupError,
    setNewGroupError,
    cloneDisplayName,
    setCloneDisplayName,
    cloneError,
    setCloneError,
    saving,
    setSaving,
  };
}
