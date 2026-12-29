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

/** Desktop table and phone cards share the DOM and are switched with CSS. */
const table = () => within(screen.getByTestId('domain-requests-desktop'));
const findInTable = async (text: string) =>
  within(await screen.findByTestId('domain-requests-desktop')).findByText(text);

let queryClient: ReturnType<typeof renderWithQueryClient>['queryClient'] | null = null;

function renderDomainRequests(props: { initialScope?: 'all' } = {}) {
  const rendered = renderWithQueryClient(<DomainRequests {...props} />);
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

describe('DomainRequests - Applications', () => {
  it('no longer offers an Applications tab (app approval lives in the classroom)', () => {
    renderWithQueryClient(<DomainRequests />);
    expect(
      screen.queryByRole('tab', { name: /Applications|Aplicaciones/i })
    ).not.toBeInTheDocument();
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

    await findInTable('example.com');
    fireEvent.click(screen.getByTitle('Approve'));

    expect(await screen.findByText(/original group/i)).toBeInTheDocument();
    expect(screen.queryByText('Target group')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Confirm' }));

    await waitFor(() => {
      expect(mockApprove).toHaveBeenCalledWith({
        id: 'req-1',
        scope: 'family',
        unblock: false,
        duration: '1h',
      });
    });
  });

  it('opens on the pending tab and only asks for pending requests', async () => {
    renderDomainRequests();

    await findInTable('example.com');
    expect(screen.getByRole('tab', { name: /Pending/ })).toHaveAttribute('aria-selected', 'true');
    expect(screen.getByRole('tab', { name: /Pending/ })).toHaveTextContent('1');
    expect(screen.queryByRole('combobox', { name: 'Filter by status' })).not.toBeInTheDocument();
    expect(mockListRequests).toHaveBeenCalledWith({ status: 'pending' });
    expect(mockListRequests).not.toHaveBeenCalledWith({});
  });

  it('loads the history only when its tab is opened and leaves the pending tab as it was', async () => {
    renderDomainRequests();

    await findInTable('example.com');
    fireEvent.change(screen.getByPlaceholderText('Domain or computer...'), {
      target: { value: 'exam' },
    });
    fireEvent.click(screen.getByRole('tab', { name: 'History' }));

    expect(await screen.findByText('No history yet')).toBeInTheDocument();
    expect(mockListRequests).toHaveBeenCalledWith({});
    expect(screen.getByRole('tabpanel')).toHaveAttribute('id', 'domain-requests-panel-history');
    expect(screen.queryByTestId('domain-requests-desktop')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('tab', { name: /Pending/ }));

    expect(screen.getByPlaceholderText('Domain or computer...')).toHaveValue('exam');
    expect(table().getByText('example.com')).toBeInTheDocument();
  });

  it('says everything is up to date when nothing is pending', async () => {
    mockListRequests.mockResolvedValue([]);
    renderDomainRequests();

    expect(await screen.findByText('All caught up')).toBeInTheDocument();
    expect(screen.queryByText('No requests match the selected filters')).not.toBeInTheDocument();
  });

  it('approves from the phone cards', async () => {
    renderDomainRequests();

    const cards = within(await screen.findByTestId('domain-requests-mobile'));
    fireEvent.click(cards.getByRole('button', { name: 'Approve' }));
    fireEvent.click(await screen.findByRole('button', { name: 'Confirm' }));

    await waitFor(() => {
      expect(mockApprove).toHaveBeenCalledWith(expect.objectContaining({ id: 'req-1' }));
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

    await findInTable('example.com');
    fireEvent.click(table().getByLabelText('Select example.com'));

    const reasonInput = screen.getByPlaceholderText('Bulk rejection reason (optional)');
    fireEvent.change(reasonInput, { target: { value: 'No aplica' } });
    expect(screen.getByDisplayValue('No aplica')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Clear selection' }));

    expect(screen.queryByDisplayValue('No aplica')).not.toBeInTheDocument();
  });

  it('asks confirmation before bulk approve', async () => {
    renderDomainRequests();

    await findInTable('example.com');
    fireEvent.click(table().getByLabelText('Select example.com'));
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

    await findInTable('example.com');
    fireEvent.click(table().getByLabelText('Select example.com'));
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

    await findInTable('example.com');

    const searchInput = screen.getByPlaceholderText('Domain or computer...');
    fireEvent.change(searchInput, { target: { value: 'zzzz-not-found' } });

    expect(screen.getByText('No requests match the selected filters')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Clear search' }));

    expect(searchInput).toHaveValue('');
    expect(table().getByText('example.com')).toBeInTheDocument();
  });

  it('matches search even with extra spaces and uppercase text', async () => {
    renderDomainRequests();

    await findInTable('example.com');

    const searchInput = screen.getByPlaceholderText('Domain or computer...');
    fireEvent.change(searchInput, { target: { value: '   EXAMPLE.COM   ' } });

    expect(table().getByText('example.com')).toBeInTheDocument();
    expect(screen.queryByText('No requests match the selected filters')).not.toBeInTheDocument();
  });

  it('keeps filters visible and allows clearing when source filter has no matches', async () => {
    renderDomainRequests();

    await findInTable('example.com');

    const sourceFilter = screen.getByRole('combobox', { name: 'Filter by source' });
    fireEvent.change(sourceFilter, { target: { value: 'firefox-extension' } });

    expect(screen.queryByText('All caught up')).not.toBeInTheDocument();
    expect(screen.getByText('No requests match the selected filters')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Clear filters' })).toBeInTheDocument();
    expect(sourceFilter).toHaveValue('firefox-extension');

    fireEvent.click(screen.getByRole('button', { name: 'Clear filters' }));

    expect(sourceFilter).toHaveValue('all');
    expect(table().getByText('example.com')).toBeInTheDocument();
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
    expect(await findInTable('own.example.com')).toBeInTheDocument();
    expect(screen.queryByText('other.example.com')).not.toBeInTheDocument();
    expect(table().getByText('Your group')).toBeInTheDocument();

    fireEvent.click(allButton);

    expect(allButton).toHaveAttribute('aria-pressed', 'true');
    expect(await findInTable('other.example.com')).toBeInTheDocument();
    expect(screen.getAllByText('Teacher Two').length).toBeGreaterThan(0);
    expect(table().getByText('No owner')).toBeInTheDocument();
  });

  it('keeps admins with own groups on All groups when opened with initialScope all', async () => {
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
    ];
    mockListRequests.mockResolvedValue(requests);

    renderDomainRequests({ initialScope: 'all' });

    const allButton = await screen.findByRole('button', { name: /all groups/i });
    const myButton = screen.getByRole('button', { name: /my groups/i });
    await waitFor(() => {
      expect(allButton).toHaveAttribute('aria-pressed', 'true');
    });
    expect(myButton).toHaveAttribute('aria-pressed', 'false');
    expect(await findInTable('other.example.com')).toBeInTheDocument();

    fireEvent.click(myButton);
    expect(myButton).toHaveAttribute('aria-pressed', 'true');
    expect(allButton).toHaveAttribute('aria-pressed', 'false');
    expect(await findInTable('own.example.com')).toBeInTheDocument();
    expect(screen.queryByText('other.example.com')).not.toBeInTheDocument();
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
});
