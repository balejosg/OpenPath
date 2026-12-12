import { useState } from 'react';
import type { AllowedGroup, GroupsActiveView, LibraryGroup } from './groupsViewModel.types';

export function useGroupsViewModelState() {
  const [activeView, setActiveView] = useState<GroupsActiveView>('my');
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
    setActiveView,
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
