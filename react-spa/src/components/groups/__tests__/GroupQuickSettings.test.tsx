import { StrictMode } from 'react';
import { QueryClientProvider } from '@tanstack/react-query';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';

import { createTestQueryClient, renderWithQueryClient } from '../../../test-utils/query';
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

const GROUPS = [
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
];

describe('GroupQuickSettings', () => {
  it('stays open where React runs every effect twice', async () => {
    mockList.mockResolvedValue(GROUPS);
    const onClose = vi.fn();
    const queryClient = createTestQueryClient();
    // The card that opens the drawer comes from this list, so it is already loaded.
    queryClient.setQueryData(['groups.list'], GROUPS);
    render(
      <StrictMode>
        <QueryClientProvider client={queryClient}>
          <GroupQuickSettings groupId="group-1" groupName="grupo-1" onClose={onClose} />
        </QueryClientProvider>
      </StrictMode>
    );

    expect(await screen.findByRole('dialog', { name: /grupo-1/ })).toBeInTheDocument();
    expect(onClose).not.toHaveBeenCalled();

    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(onClose).toHaveBeenCalled());
  });

  it('opens the drawer for the group, deletes it, refreshes the list and closes', async () => {
    mockList.mockResolvedValue(GROUPS);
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
