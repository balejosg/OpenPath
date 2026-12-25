import React, { useState } from 'react';
import { CloneGroupModal } from '../components/groups/CloneGroupModal';
import { CreateGroupModal } from '../components/groups/CreateGroupModal';
import { GroupQuickSettings } from '../components/groups/GroupQuickSettings';
import { GroupsFilterBar, type GroupStatusFilter } from '../components/groups/GroupsFilterBar';
import { GroupsGrid } from '../components/groups/GroupsGrid';
import { GroupsHeader } from '../components/groups/GroupsHeader';
import { useToast } from '../components/ui/Toast';
import { useGroupsViewModel } from '../hooks/useGroupsViewModel';

interface GroupsProps {
  onNavigateToRules: (group: { id: string; name: string; readOnly?: boolean }) => void;
  headerActions?: React.ReactNode;
}

const Groups: React.FC<GroupsProps> = ({ onNavigateToRules, headerActions }) => {
  const { ToastContainer } = useToast();
  const viewModel = useGroupsViewModel({ onNavigateToRules });
  const [search, setSearch] = useState('');
  const [statusFilter, setStatusFilter] = useState<GroupStatusFilter>('all');
  const [settingsGroup, setSettingsGroup] = useState<{ id: string; name: string } | null>(null);

  const query = search.trim().toLocaleLowerCase();
  const filteredGroups = viewModel.groups.filter(
    (group) =>
      (statusFilter === 'all' || group.status === statusFilter) &&
      (!query ||
        [group.name, group.displayName, group.description, group.ownerName].some((value) =>
          value?.toLocaleLowerCase().includes(query)
        ))
  );
  const clearFilters = () => {
    setSearch('');
    setStatusFilter('all');
  };

  return (
    <div className="space-y-6">
      <GroupsHeader
        activeView={viewModel.activeView}
        admin={viewModel.admin}
        canCreateGroups={viewModel.canCreateGroups}
        myCount={viewModel.myGroupCount}
        allCount={viewModel.allGroupCount}
        onActiveViewChange={viewModel.setActiveView}
        onOpenNewModal={viewModel.openNewModal}
        headerActions={headerActions}
      />

      <GroupsFilterBar
        search={search}
        status={statusFilter}
        onSearchChange={setSearch}
        onStatusChange={setStatusFilter}
      />

      <GroupsGrid
        activeView={viewModel.activeView}
        groups={filteredGroups}
        hiddenByFilters={viewModel.groups.length > 0 && filteredGroups.length === 0}
        onClearFilters={clearFilters}
        onOpenSettings={setSettingsGroup}
        loading={viewModel.loading}
        error={viewModel.error}
        admin={viewModel.admin}
        teacherCanCreateGroups={viewModel.teacherCanCreateGroups}
        onRetry={() => {
          void viewModel.refetchActiveView();
        }}
        onOpenNewModal={viewModel.openNewModal}
        onNavigateToRules={onNavigateToRules}
        onOpenCloneModal={viewModel.openCloneModal}
      />

      {settingsGroup && (
        <GroupQuickSettings
          key={settingsGroup.id}
          groupId={settingsGroup.id}
          groupName={settingsGroup.name}
          onClose={() => setSettingsGroup(null)}
        />
      )}

      <CreateGroupModal
        isOpen={viewModel.showNewModal}
        saving={viewModel.saving}
        name={viewModel.newGroupName}
        error={viewModel.newGroupError}
        onClose={viewModel.closeNewModal}
        onNameChange={viewModel.handleNewGroupNameChange}
        onCreate={() => {
          void viewModel.handleCreateGroup();
        }}
      />

      <CloneGroupModal
        isOpen={viewModel.showCloneModal}
        cloneSource={viewModel.cloneSource}
        saving={viewModel.saving}
        displayName={viewModel.cloneDisplayName}
        error={viewModel.cloneError}
        onClose={viewModel.closeCloneModal}
        onDisplayNameChange={viewModel.handleCloneDisplayNameChange}
        onClone={() => {
          void viewModel.handleCloneGroup();
        }}
      />

      <ToastContainer />
    </div>
  );
};

export default Groups;
