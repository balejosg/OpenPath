import type React from 'react';
import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { GroupsGrid } from '../GroupsGrid';

describe('GroupsGrid', () => {
  it('renders library groups and dispatches clone and read-only navigation actions', () => {
    const onNavigateToRules = vi.fn();
    const onOpenCloneModal = vi.fn();

    render(
      <GroupsGrid
        activeView="library"
        groups={[
          {
            id: 'library-1',
            name: 'biblioteca',
            displayName: 'Biblioteca',
            description: 'Biblioteca',
            domainCount: 4,
            status: 'Active',
            visibility: 'instance_public',
            isOwn: false,
            ownerName: null,
          },
        ]}
        loading={false}
        error={null}
        admin
        teacherCanCreateGroups={false}
        onRetry={vi.fn()}
        onOpenNewModal={vi.fn()}
        onNavigateToRules={onNavigateToRules}
        onOpenCloneModal={onOpenCloneModal}
      />
    );

    fireEvent.click(screen.getByRole('button', { name: /view/i }));
    fireEvent.click(screen.getByRole('button', { name: /clone/i }));

    expect(onNavigateToRules).toHaveBeenCalledTimes(1);
    expect(onNavigateToRules).toHaveBeenCalledWith({
      id: 'library-1',
      name: 'Biblioteca',
      readOnly: true,
    });
    expect(onOpenCloneModal).toHaveBeenCalledWith('library-1');
  });

  it('navigates to domains when clicking the card or action and renders no dead overflow button', () => {
    const onNavigateToRules = vi.fn();

    render(
      <GroupsGrid
        activeView="my"
        groups={[
          {
            id: 'group-1',
            name: 'grupo-1',
            displayName: 'Grupo 1',
            description: 'Grupo 1',
            domainCount: 3,
            status: 'Active',
            visibility: 'private',
            isOwn: true,
            ownerName: 'Admin',
          },
        ]}
        loading={false}
        error={null}
        admin
        teacherCanCreateGroups={false}
        onRetry={vi.fn()}
        onOpenNewModal={vi.fn()}
        onNavigateToRules={onNavigateToRules}
        onOpenCloneModal={vi.fn()}
      />
    );

    // The card itself, clone and manage domains.
    expect(screen.getAllByRole('button')).toHaveLength(3);
    expect(screen.getByText('Active')).toBeInTheDocument();

    fireEvent.click(screen.getByText('grupo-1'));
    expect(onNavigateToRules).toHaveBeenNthCalledWith(1, { id: 'group-1', name: 'grupo-1' });

    fireEvent.click(screen.getByRole('button', { name: /manage domains/i }));
    expect(onNavigateToRules).toHaveBeenNthCalledWith(2, { id: 'group-1', name: 'grupo-1' });
  });

  it('opens the rules from the focused card with Enter or Space, not from its buttons', () => {
    const onNavigateToRules = vi.fn();

    render(
      <GroupsGrid
        activeView="my"
        groups={[
          {
            id: 'group-1',
            name: 'grupo-1',
            displayName: 'Grupo 1',
            description: 'Grupo 1',
            domainCount: 3,
            status: 'Active',
            visibility: 'private',
            isOwn: true,
            ownerName: 'Admin',
          },
        ]}
        loading={false}
        error={null}
        admin
        teacherCanCreateGroups={false}
        onRetry={vi.fn()}
        onOpenNewModal={vi.fn()}
        onNavigateToRules={onNavigateToRules}
        onOpenCloneModal={vi.fn()}
      />
    );

    const card = screen.getByRole('button', { name: 'grupo-1' });
    expect(card).toHaveAttribute('tabindex', '0');

    fireEvent.keyDown(card, { key: 'Enter' });
    fireEvent.keyDown(card, { key: ' ' });
    fireEvent.keyDown(screen.getByTitle(/manage domains/i), { key: 'Enter' });

    expect(onNavigateToRules).toHaveBeenCalledTimes(2);
  });

  describe('cloning from My groups', () => {
    const ownGroup = {
      id: 'group-1',
      name: 'grupo-1',
      displayName: 'Grupo 1',
      description: 'Grupo 1',
      domainCount: 3,
      status: 'Active' as const,
      visibility: 'private' as const,
      isOwn: true,
      ownerName: 'Teacher',
    };

    function renderTeacherGrid(overrides: Partial<React.ComponentProps<typeof GroupsGrid>> = {}) {
      const onNavigateToRules = vi.fn();
      const onOpenCloneModal = vi.fn();
      render(
        <GroupsGrid
          activeView="my"
          groups={[ownGroup]}
          loading={false}
          error={null}
          admin={false}
          teacherCanCreateGroups
          onRetry={vi.fn()}
          onOpenNewModal={vi.fn()}
          onNavigateToRules={onNavigateToRules}
          onOpenCloneModal={onOpenCloneModal}
          {...overrides}
        />
      );
      return { onNavigateToRules, onOpenCloneModal };
    }

    it('lets a teacher clone a group without opening its rules', () => {
      const { onNavigateToRules, onOpenCloneModal } = renderTeacherGrid();

      fireEvent.click(screen.getByRole('button', { name: 'Clone grupo-1' }));

      expect(onOpenCloneModal).toHaveBeenCalledWith('group-1');
      expect(onNavigateToRules).not.toHaveBeenCalled();
    });

    it('disables cloning for inactive groups and says why', () => {
      const { onOpenCloneModal } = renderTeacherGrid({
        groups: [{ ...ownGroup, status: 'Inactive' }],
      });

      const cloneButton = screen.getByRole('button', { name: 'Clone grupo-1' });
      expect(cloneButton).toBeDisabled();
      expect(cloneButton).toHaveAttribute('title', 'Inactive groups cannot be cloned');
      fireEvent.click(cloneButton);
      expect(onOpenCloneModal).not.toHaveBeenCalled();
    });

    it('hides cloning from users who cannot create groups', () => {
      renderTeacherGrid({ teacherCanCreateGroups: false });

      expect(screen.queryByRole('button', { name: /clone/i })).not.toBeInTheDocument();
    });
  });
});
