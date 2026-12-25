import { fireEvent, screen, waitFor } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';

import { renderWithQueryClient } from '../../../test-utils/query';
import { GroupQuickSettings } from '../GroupQuickSettings';

const mockList = vi.fn();
const mockDelete = vi.fn();

vi.mock('../../../lib/trpc', () => ({
  trpc: {
    groups: {
      list: { query: (): unknown => mockList() },
      delete: { mutate: (input: unknown): unknown => mockDelete(input) },
      deletionStatus: { query: () => Promise.resolve({ canDelete: true, usages: [] }) },
    },
  },
}));

vi.mock('../../../lib/auth', () => ({
  isAdmin: () => true,
  isTeacher: () => false,
  getCurrentUser: () => ({ id: 'admin-1' }),
}));

describe('GroupQuickSettings', () => {
  it('opens the drawer for the group, deletes it, refreshes the list and closes', async () => {
    mockList.mockResolvedValue([
      {
        id: 'group-1',
        name: 'grupo-1',
        displayName: 'Grupo 1',
        enabled: true,
        visibility: 'private',
        whitelistCount: 0,
        blockedSubdomainCount: 0,
        blockedPathCount: 0,
      },
    ]);
    mockDelete.mockResolvedValue({ deleted: true });
    const onClose = vi.fn();
    renderWithQueryClient(
      <GroupQuickSettings groupId="group-1" groupName="grupo-1" onClose={onClose} />
    );

    fireEvent.click(await screen.findByRole('button', { name: 'Delete group' }));
    const loadsBeforeDelete = mockList.mock.calls.length;
    const confirmButtons = await screen.findAllByRole('button', { name: /delete/i });
    fireEvent.click(confirmButtons[confirmButtons.length - 1]);

    await waitFor(() => expect(mockDelete).toHaveBeenCalledWith({ id: 'group-1' }));
    await waitFor(() => expect(onClose).toHaveBeenCalled());
    expect(mockList.mock.calls.length).toBeGreaterThan(loadsBeforeDelete);
  });
});
