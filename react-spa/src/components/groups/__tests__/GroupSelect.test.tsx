import { render, screen, fireEvent } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { GroupSelect } from '../GroupSelect';

const { isAdminMock, getCurrentUserMock } = vi.hoisted(() => ({
  isAdminMock: vi.fn(() => false),
  getCurrentUserMock: vi.fn<() => { id: string } | null>(() => ({ id: 'admin-1' })),
}));

vi.mock('../../../lib/auth', () => ({
  isAdmin: () => isAdminMock(),
  getCurrentUser: () => getCurrentUserMock(),
}));

describe('GroupSelect', () => {
  beforeEach(() => {
    isAdminMock.mockReturnValue(false);
    getCurrentUserMock.mockReturnValue({ id: 'admin-1' });
  });

  it('includes a none option by default', () => {
    render(
      <GroupSelect
        id="g"
        value=""
        onChange={() => undefined}
        groups={[{ id: 'g1', name: 'n1', displayName: 'Grupo 1', enabled: true }]}
      />
    );

    expect(screen.getByRole('option', { name: 'No group' })).toBeInTheDocument();
    expect(screen.getByRole('option', { name: 'n1' })).toBeInTheDocument();
    expect(screen.queryByRole('option', { name: 'Grupo 1' })).not.toBeInTheDocument();
  });

  it('injects an unknown selected value when not present in groups', () => {
    render(
      <GroupSelect
        id="g"
        value="unknown"
        onChange={() => undefined}
        groups={[{ id: 'g1', name: 'n1', displayName: 'Grupo 1', enabled: true }]}
        unknownValueLabel="Aplicado por otro profesor"
      />
    );

    expect(screen.getByRole('option', { name: 'Aplicado por otro profesor' })).toBeInTheDocument();
  });

  it('hides inactive groups when inactiveBehavior=hide', () => {
    render(
      <GroupSelect
        id="g"
        value=""
        onChange={() => undefined}
        inactiveBehavior="hide"
        groups={[
          { id: 'g1', name: 'Active', displayName: 'Active description', enabled: true },
          { id: 'g2', name: 'Inactive', displayName: 'Inactive description', enabled: false },
        ]}
      />
    );

    expect(screen.getByRole('option', { name: 'Active' })).toBeInTheDocument();
    expect(screen.queryByRole('option', { name: /Inactive/ })).not.toBeInTheDocument();
  });

  it('disables inactive groups when inactiveBehavior=disable', () => {
    render(
      <GroupSelect
        id="g"
        value=""
        onChange={() => undefined}
        inactiveBehavior="disable"
        groups={[
          { id: 'g1', name: 'Active', displayName: 'Active description', enabled: true },
          { id: 'g2', name: 'Inactive', displayName: 'Inactive description', enabled: false },
        ]}
      />
    );

    const inactive = screen.getByRole('option', { name: 'Inactive (Inactive)' });
    expect(inactive).toBeDisabled();
  });

  it('calls onChange with the new value', () => {
    const onChange = vi.fn();
    render(
      <GroupSelect
        id="g"
        value=""
        onChange={onChange}
        groups={[{ id: 'g1', name: 'n1', displayName: 'Grupo 1', enabled: true }]}
      />
    );

    fireEvent.change(screen.getByRole('combobox'), { target: { value: 'g1' } });
    expect(onChange).toHaveBeenCalledWith('g1');
  });

  it('groups own and other groups for admins in two optgroups', () => {
    isAdminMock.mockReturnValue(true);

    const { container } = render(
      <GroupSelect
        id="g"
        value=""
        onChange={() => undefined}
        currentUserId="admin-1"
        groups={[
          { id: 'own-1', name: 'Own group', ownerUserId: 'admin-1', enabled: true },
          { id: 'other-1', name: 'Other group', ownerUserId: 'teacher-2', enabled: true },
          { id: 'orphan-1', name: 'Orphan group', ownerUserId: null, enabled: true },
        ]}
      />
    );

    const optgroups = Array.from(container.querySelectorAll('optgroup'));
    expect(optgroups.map((group) => group.getAttribute('label'))).toEqual([
      'My groups',
      'Other groups',
    ]);
    expect(
      Array.from(optgroups[0]?.querySelectorAll('option') ?? []).map((option) => option.textContent)
    ).toEqual(['Own group']);
    expect(
      Array.from(optgroups[1]?.querySelectorAll('option') ?? []).map((option) => option.textContent)
    ).toEqual(['Other group', 'Orphan group']);
    expect(screen.queryByText(/Teacher/)).not.toBeInTheDocument();
  });

  it('renders a flat list when only own or only other groups exist, or for teachers', () => {
    isAdminMock.mockReturnValue(true);

    const ownOnly = render(
      <GroupSelect
        id="g-own"
        value=""
        onChange={() => undefined}
        currentUserId="admin-1"
        groups={[{ id: 'own-1', name: 'Own group', ownerUserId: 'admin-1', enabled: true }]}
      />
    );
    expect(ownOnly.container.querySelectorAll('optgroup')).toHaveLength(0);
    ownOnly.unmount();

    isAdminMock.mockReturnValue(false);
    const teacher = render(
      <GroupSelect
        id="g-teacher"
        value=""
        onChange={() => undefined}
        currentUserId="teacher-2"
        groups={[
          { id: 'own-1', name: 'Own group', ownerUserId: 'teacher-2', enabled: true },
          { id: 'other-1', name: 'Other group', ownerUserId: 'admin-1', enabled: true },
        ]}
      />
    );
    expect(teacher.container.querySelectorAll('optgroup')).toHaveLength(0);
  });
});
