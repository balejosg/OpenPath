import { render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { UserRole } from '../../../types';
import { UsersTable } from '../UsersTable';

describe('UsersTable', () => {
  it('reveals the row actions when one of them receives keyboard focus, and on touch', () => {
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

    const actions = screen.getByTitle(/edit/i).parentElement;
    expect(actions).toHaveClass('sm:group-focus-within:opacity-100', 'touch:opacity-100');
  });
});
