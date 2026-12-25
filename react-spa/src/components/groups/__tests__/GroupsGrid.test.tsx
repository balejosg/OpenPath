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

    // The card itself and its single action.
    expect(screen.getAllByRole('button')).toHaveLength(2);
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
});
