import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { screen, fireEvent, waitFor, within } from '@testing-library/react';
import { focusManager } from '@tanstack/react-query';
import DomainRequests from '../DomainRequests';
import { renderWithQueryClient } from '../../test-utils/query';

focusManager.setEventListener((handleFocus) => {
  const onVisibilityChange = () => {
    handleFocus(document.visibilityState === 'visible');
  };
  const onFocus = () => {
    handleFocus(true);
  };

  window.addEventListener('visibilitychange', onVisibilityChange, false);
  window.addEventListener('focus', onFocus, false);
  return () => {
    window.removeEventListener('visibilitychange', onVisibilityChange);
    window.removeEventListener('focus', onFocus);
  };
});

let queryClient: ReturnType<typeof renderWithQueryClient>['queryClient'] | null = null;

function renderDomainRequests() {
  const rendered = renderWithQueryClient(<DomainRequests />);
  queryClient = rendered.queryClient;
  return rendered;
}

afterEach(() => {
  queryClient?.clear();
  queryClient = null;
});

const {
  mockListRequests,
  mockListGroups,
  mockApprove,
  mockReject,
  mockIsAdmin,
  mockGetCurrentUser,
} = vi.hoisted(() => ({
  mockListRequests: vi.fn(),
  mockListGroups: vi.fn(),
  mockApprove: vi.fn(),
  mockReject: vi.fn(),
  mockIsAdmin: vi.fn(() => false),
  mockGetCurrentUser: vi.fn<() => { id: string } | null>(() => null),
}));

vi.mock('../../lib/auth', () => ({
  isAdmin: () => mockIsAdmin(),
  getCurrentUser: () => mockGetCurrentUser(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    requests: {
      list: {
        query: mockListRequests,
      },
      listGroups: {
        query: mockListGroups,
      },
      approve: {
        mutate: mockApprove,
      },
      reject: {
        mutate: mockReject,
      },
      delete: {
        mutate: vi.fn(),
      },
    },
  },
}));

describe('DomainRequests - Applications tab', () => {
  it('shows pending application requests in the Applications tab', async () => {
    const appsClient = {
      listApprovedApps: vi.fn().mockResolvedValue([]),
      listAppRequests: vi.fn().mockResolvedValue([
        {
          id: 'app-req-1',
          classroomId: 'classroom-1',
          publisherName: 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
          productName: 'VISUAL STUDIO CODE',
          displayName: 'Visual Studio Code',
          sampleBinary: 'Code.exe',
          reason: null,
          clientVersion: '1.0.0',
          status: 'pending' as const,
          requestCount: 1,
          machineHostnames: ['pc01'],
          createdAt: '2026-12-18T09:00:00.000Z',
          updatedAt: '2026-12-18T09:00:00.000Z',
          resolvedAt: null,
          resolvedBy: null,
          resolutionNote: null,
          publisherOrganization: 'MICROSOFT CORPORATION',
          interpreterWarning: true,
        },
      ]),
      approveAppRequest: vi.fn().mockResolvedValue({}),
      rejectAppRequest: vi.fn().mockResolvedValue({ ok: true as const }),
      removeApprovedApp: vi.fn().mockResolvedValue({ ok: true as const }),
    };

    renderWithQueryClient(<DomainRequests appsClient={appsClient} />);
    fireEvent.click(screen.getByRole('tab', { name: /Applications/i }));

    expect(
      await screen.findByText('VISUAL STUDIO CODE · MICROSOFT CORPORATION')
    ).toBeInTheDocument();
    expect(appsClient.listAppRequests).toHaveBeenCalledWith({ status: 'pending' });
  });
});

describe('DomainRequests - Original group approval', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockIsAdmin.mockReturnValue(false);
    mockGetCurrentUser.mockReturnValue(null);
    mockListRequests.mockResolvedValue([
      {
        id: 'req-1',
        domain: 'example.com',
        reason: 'Need for class',
        requesterEmail: 'teacher@example.com',
        groupId: 'group-1',

        status: 'pending',
        createdAt: new Date().toISOString(),
        updatedAt: new Date().toISOString(),
        resolvedAt: null,
        resolvedBy: null,
      },
    ]);
    mockListGroups.mockResolvedValue([{ id: 'group-1', path: 'group-1', name: 'Grupo 1' }]);
    mockApprove.mockResolvedValue({ success: true });
    mockReject.mockResolvedValue({ success: true });
  });

  it('approves the whole family by default and shows original group', async () => {
    renderDomainRequests();

    await screen.findByText('example.com');
    fireEvent.click(screen.getByTitle('Approve'));

    expect(await screen.findByText(/original group/i)).toBeInTheDocument();
    expect(screen.queryByText('Target group')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Confirm' }));

    await waitFor(() => {
      expect(mockApprove).toHaveBeenCalledWith({
        id: 'req-1',
        scope: 'family',
        unblock: false,
        duration: 'permanent',
      });
    });
  });

  it('refreshes list when the window regains focus', async () => {
    renderDomainRequests();

    await waitFor(() => {
      expect(mockListRequests).toHaveBeenCalledTimes(1);
    });

    fireEvent(window, new Event('focus'));

    await waitFor(() => {
      expect(mockListRequests).toHaveBeenCalledTimes(2);
    });
  });

  it('clears bulk reject reason when clearing selection', async () => {
    renderDomainRequests();

    await screen.findByText('example.com');
    fireEvent.click(screen.getByLabelText('Select example.com'));

    const reasonInput = screen.getByPlaceholderText('Bulk rejection reason (optional)');
    fireEvent.change(reasonInput, { target: { value: 'No aplica' } });
    expect(screen.getByDisplayValue('No aplica')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Clear selection' }));

    expect(screen.queryByDisplayValue('No aplica')).not.toBeInTheDocument();
  });

  it('asks confirmation before bulk approve', async () => {
    renderDomainRequests();

    await screen.findByText('example.com');
    fireEvent.click(screen.getByLabelText('Select example.com'));
    fireEvent.click(screen.getByRole('button', { name: 'Approve selected' }));

    expect(mockApprove).not.toHaveBeenCalled();

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByRole('heading', { name: 'Approve requests' })).toBeInTheDocument();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));

    expect(screen.queryByRole('heading', { name: 'Approve requests' })).not.toBeInTheDocument();
    expect(mockApprove).not.toHaveBeenCalled();
  });

  it('asks confirmation before bulk reject', async () => {
    renderDomainRequests();

    await screen.findByText('example.com');
    fireEvent.click(screen.getByLabelText('Select example.com'));
    fireEvent.click(screen.getByRole('button', { name: 'Reject selected' }));

    expect(mockReject).not.toHaveBeenCalled();

    const dialog = await screen.findByRole('dialog');
    expect(within(dialog).getByRole('heading', { name: 'Reject requests' })).toBeInTheDocument();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));

    expect(screen.queryByRole('heading', { name: 'Reject requests' })).not.toBeInTheDocument();
    expect(mockReject).not.toHaveBeenCalled();
  });

  it('clears search and restores the table when using clear button', async () => {
    renderDomainRequests();

    await screen.findByText('example.com');

    const searchInput = screen.getByPlaceholderText('Search by domain or computer...');
    fireEvent.change(searchInput, { target: { value: 'zzzz-not-found' } });

    expect(screen.getByText('No requests match the selected filters')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Clear search' }));

    expect(searchInput).toHaveValue('');
    expect(screen.getByText('example.com')).toBeInTheDocument();
  });

  it('matches search even with extra spaces and uppercase text', async () => {
    renderDomainRequests();

    await screen.findByText('example.com');

    const searchInput = screen.getByPlaceholderText('Search by domain or computer...');
    fireEvent.change(searchInput, { target: { value: '   EXAMPLE.COM   ' } });

    expect(screen.getByText('example.com')).toBeInTheDocument();
    expect(screen.queryByText('No requests match the selected filters')).not.toBeInTheDocument();
  });

  it('keeps filters visible and allows clearing when source filter has no matches', async () => {
    renderDomainRequests();

    await screen.findByText('example.com');

    const sourceFilter = screen.getByRole('combobox', { name: 'Filter by source' });
    fireEvent.change(sourceFilter, { target: { value: 'firefox-extension' } });

    expect(screen.queryByText('All caught up')).not.toBeInTheDocument();
    expect(screen.getByText('No requests match the selected filters')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Clear filters' })).toBeInTheDocument();
    expect(sourceFilter).toHaveValue('firefox-extension');

    fireEvent.click(screen.getByRole('button', { name: 'Clear filters' }));

    expect(sourceFilter).toHaveValue('all');
    expect(screen.getByText('example.com')).toBeInTheDocument();
  });

  it('disables bulk selection header in approved filter with contextual title', async () => {
    const pendingRequest = {
      id: 'req-pending',
      domain: 'pending.example.com',
      reason: 'Need for class',
      requesterEmail: 'teacher@example.com',
      groupId: 'group-1',

      status: 'pending',
      createdAt: new Date().toISOString(),
      updatedAt: new Date().toISOString(),
      resolvedAt: null,
      resolvedBy: null,
    };
    const approvedRequest = {
      id: 'req-approved',
      domain: 'approved.example.com',
      reason: 'Already approved',
      requesterEmail: 'teacher@example.com',
      groupId: 'group-1',

      status: 'approved',
      createdAt: new Date().toISOString(),
      updatedAt: new Date().toISOString(),
      resolvedAt: new Date().toISOString(),
      resolvedBy: 'admin@example.com',
    };

    mockListRequests.mockImplementation((input?: { status?: string }) => {
      if (input?.status === 'approved') {
        return Promise.resolve([approvedRequest]);
      }
      return Promise.resolve([pendingRequest, approvedRequest]);
    });

    renderDomainRequests();

    await screen.findByText('pending.example.com');

    const statusFilter = screen.getByRole('combobox', { name: 'Filter by status' });
    fireEvent.change(statusFilter, { target: { value: 'approved' } });

    await screen.findByText('approved.example.com');

    const bulkSelectHeader = screen.getByRole('checkbox', { name: 'Bulk select page' });
    expect(bulkSelectHeader).toBeDisabled();
    expect(bulkSelectHeader).toHaveAttribute(
      'title',
      'Bulk selection is not available for this filter'
    );
    expect(screen.queryByLabelText('Select approved.example.com')).not.toBeInTheDocument();
  });

  it('opens admins on My groups when they own one, filters by scope and shows ownership badges', async () => {
    mockIsAdmin.mockReturnValue(true);
    mockGetCurrentUser.mockReturnValue({ id: 'admin-1' });
    mockListGroups.mockResolvedValue([
      {
        id: 'group-1',
        path: 'group-1',
        name: 'My Group',
        ownerUserId: 'admin-1',
        ownerName: 'Admin One',
      },
      {
        id: 'group-2',
        path: 'group-2',
        name: 'Other Group',
        ownerUserId: 'teacher-2',
        ownerName: 'Teacher Two',
      },
      {
        id: 'group-3',
        path: 'group-3',
        name: 'Orphan Group',
        ownerUserId: null,
        ownerName: null,
      },
    ]);
    const requests = [
      {
        id: 'req-own',
        domain: 'own.example.com',
        reason: 'Need for class',
        requesterEmail: 'teacher@example.com',
        groupId: 'group-1',
        status: 'pending',
        createdAt: new Date().toISOString(),
        updatedAt: new Date().toISOString(),
        resolvedAt: null,
        resolvedBy: null,
      },
      {
        id: 'req-other',
        domain: 'other.example.com',
        reason: 'Need for class',
        requesterEmail: 'teacher@example.com',
        groupId: 'group-2',
        status: 'pending',
        createdAt: new Date().toISOString(),
        updatedAt: new Date().toISOString(),
        resolvedAt: null,
        resolvedBy: null,
      },
      {
        id: 'req-orphan',
        domain: 'orphan.example.com',
        reason: 'Need for class',
        requesterEmail: 'teacher@example.com',
        groupId: 'group-3',
        status: 'pending',
        createdAt: new Date().toISOString(),
        updatedAt: new Date().toISOString(),
        resolvedAt: null,
        resolvedBy: null,
      },
    ];
    mockListRequests.mockImplementation((input?: { status?: string }) => {
      if (input?.status === 'pending') {
        return Promise.resolve(requests.filter((request) => request.status === 'pending'));
      }
      return Promise.resolve(requests);
    });

    renderDomainRequests();

    const myButton = await screen.findByRole('button', { name: /my groups/i });
    const allButton = screen.getByRole('button', { name: /all groups/i });

    await waitFor(() => {
      expect(myButton).toHaveAttribute('aria-pressed', 'true');
    });
    expect(allButton).toHaveAttribute('aria-pressed', 'false');
    expect(myButton).toHaveTextContent('1');
    expect(allButton).toHaveTextContent('3');
    expect(await screen.findByText('own.example.com')).toBeInTheDocument();
    expect(screen.queryByText('other.example.com')).not.toBeInTheDocument();
    expect(screen.getByText('Your group')).toBeInTheDocument();

    fireEvent.click(allButton);

    expect(allButton).toHaveAttribute('aria-pressed', 'true');
    expect(await screen.findByText('other.example.com')).toBeInTheDocument();
    expect(screen.getAllByText('Teacher Two').length).toBeGreaterThan(0);
    expect(screen.getByText('No owner')).toBeInTheDocument();
  });

  it('opens admins with no own groups on All groups', async () => {
    mockIsAdmin.mockReturnValue(true);
    mockGetCurrentUser.mockReturnValue({ id: 'admin-1' });
    mockListGroups.mockResolvedValue([
      {
        id: 'group-2',
        path: 'group-2',
        name: 'Other Group',
        ownerUserId: 'teacher-2',
        ownerName: 'Teacher Two',
      },
    ]);

    renderDomainRequests();

    const allButton = await screen.findByRole('button', { name: /all groups/i });
    await waitFor(() => {
      expect(allButton).toHaveAttribute('aria-pressed', 'true');
    });
    expect(screen.getByRole('button', { name: /my groups/i })).toHaveAttribute(
      'aria-pressed',
      'false'
    );
  });

  it('keeps pending badges accurate when the status filter is not pending', async () => {
    mockIsAdmin.mockReturnValue(true);
    mockGetCurrentUser.mockReturnValue({ id: 'admin-1' });
    mockListGroups.mockResolvedValue([
      {
        id: 'group-1',
        path: 'group-1',
        name: 'My Group',
        ownerUserId: 'admin-1',
        ownerName: 'Admin One',
      },
    ]);
    const pendingRequest = {
      id: 'req-pending',
      domain: 'pending.example.com',
      reason: 'Need for class',
      requesterEmail: 'teacher@example.com',
      groupId: 'group-1',
      status: 'pending',
      createdAt: new Date().toISOString(),
      updatedAt: new Date().toISOString(),
      resolvedAt: null,
      resolvedBy: null,
    };
    const approvedRequest = {
      ...pendingRequest,
      id: 'req-approved',
      domain: 'approved.example.com',
      status: 'approved',
      resolvedAt: new Date().toISOString(),
      resolvedBy: 'admin@example.com',
    };
    mockListRequests.mockImplementation((input?: { status?: string }) => {
      if (input?.status === 'pending') return Promise.resolve([pendingRequest]);
      if (input?.status === 'approved') return Promise.resolve([approvedRequest]);
      return Promise.resolve([pendingRequest, approvedRequest]);
    });

    renderDomainRequests();

    const myButton = await screen.findByRole('button', { name: /my groups/i });
    await waitFor(() => {
      expect(myButton).toHaveAttribute('aria-pressed', 'true');
    });

    fireEvent.change(screen.getByRole('combobox', { name: 'Filter by status' }), {
      target: { value: 'approved' },
    });

    expect(await screen.findByText('approved.example.com')).toBeInTheDocument();
    expect(screen.queryByText('pending.example.com')).not.toBeInTheDocument();
    expect(myButton).toHaveTextContent('1');
    expect(screen.getByRole('button', { name: /all groups/i })).toHaveTextContent('1');
  });
});
