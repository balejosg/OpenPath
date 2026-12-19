import { render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import NewClassroomModal from '../NewClassroomModal';

vi.mock('../../../lib/auth', () => ({
  isAdmin: () => true,
  getCurrentUser: () => ({ id: 'admin-1' }),
}));

describe('NewClassroomModal', () => {
  it('uses grouped ownership options in the initial group selector', () => {
    render(
      <NewClassroomModal
        isOpen
        saving={false}
        newName=""
        newGroup=""
        newError=""
        groups={[
          { id: 'own-1', name: 'Own group', ownerUserId: 'admin-1', enabled: true },
          { id: 'other-1', name: 'Other group', ownerUserId: 'teacher-2', enabled: true },
        ]}
        onClose={vi.fn()}
        onNameChange={vi.fn()}
        onGroupChange={vi.fn()}
        onCreate={vi.fn()}
      />
    );

    const select = screen.getByLabelText('Initial group');
    expect(select).toBeInTheDocument();
    const optgroups = Array.from(select.querySelectorAll('optgroup'));
    expect(optgroups.map((group) => group.getAttribute('label'))).toEqual([
      'My groups',
      'Other groups',
    ]);
  });
});
