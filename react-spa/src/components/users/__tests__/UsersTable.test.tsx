import { render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { UserRole } from '../../../types';
import { UsersTable } from '../UsersTable';

describe('UsersTable', () => {
  const renderOneUser = () => {
    const user = {
      id: 'user-1',
      name: 'Ada',
      email: 'ada@example.com',
      roles: [UserRole.TEACHER],
      status: 'Active' as const,
    };

    render(
      <UsersTable
        deleting={false}
        error={null}
        fetchUsers={vi.fn()}
        fetching={false}
        filteredUsers={[user]}
        hasData
        hasNextPage={false}
        hasPreviousPage={false}
        hasVisibleData
        rangeEnd={1}
        rangeStart={1}
        setPageIndex={vi.fn()}
        showInitialLoading={false}
        totalCount={1}
        visibleUsers={[user]}
        onOpenEditModal={vi.fn()}
        onRequestDeleteUser={vi.fn()}
        onRequestPasswordReset={vi.fn()}
      />
    );
  };

  it('reveals the row actions when one of them receives keyboard focus, and on touch', () => {
    renderOneUser();

    const actions = screen.getByTitle(/edit/i).parentElement;
    expect(actions).toHaveClass('sm:group-focus-within:opacity-100', 'touch:opacity-100');
  });

  it('reads as a labelled card below md, without the internal id', () => {
    renderOneUser();

    const table = screen.getByTestId('users-table');
    expect(table).toHaveClass('card-table');
    expect(table).toHaveAttribute('role', 'table');
    const row = screen.getAllByRole('row')[1];
    expect(row).toHaveAttribute('role', 'row');
    expect(Array.from(row.querySelectorAll('td'), (cell) => cell.dataset.label)).toEqual([
      'User',
      'Email',
      'Roles',
      'Status',
      undefined,
    ]);
    for (const cell of row.querySelectorAll('td')) expect(cell).toHaveAttribute('role', 'cell');
    expect(screen.getByText('ID: user-1')).toHaveClass('hidden', 'md:block');
    expect(screen.getByTestId('users-summary')).toHaveClass('flex-wrap');
  });
});
