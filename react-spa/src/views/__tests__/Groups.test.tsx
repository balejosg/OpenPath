import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, screen, waitFor } from '@testing-library/react';
import Groups from '../Groups';
import { renderWithQueryClient } from '../../test-utils/query';

let queryClient: ReturnType<typeof renderWithQueryClient>['queryClient'] | null = null;

function renderGroups(props?: Partial<React.ComponentProps<typeof Groups>>) {
  const rendered = renderWithQueryClient(
    <Groups onNavigateToRules={props?.onNavigateToRules ?? vi.fn()} />
  );
  queryClient = rendered.queryClient;
  return rendered;
}

afterEach(() => {
  queryClient?.clear();
  queryClient = null;
});

const mockListGroups = vi.fn();
const mockCreateGroup = vi.fn();
const mockUpdateGroup = vi.fn();
const mockLibraryListGroups = vi.fn();
const mockCloneGroup = vi.fn();
const isAdminMock = vi.fn(() => true);
const isTeacherMock = vi.fn(() => false);
const getCurrentUserMock = vi.fn<() => { id: string } | null>(() => ({ id: 'admin-1' }));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    groups: {
      list: { query: (): unknown => mockListGroups() },
      create: { mutate: (input: unknown): unknown => mockCreateGroup(input) },
      update: { mutate: (input: unknown): unknown => mockUpdateGroup(input) },
      libraryList: { query: (): unknown => mockLibraryListGroups() },
      clone: { mutate: (input: unknown): unknown => mockCloneGroup(input) },
    },
  },
}));

vi.mock('../../components/ui/Toast', () => ({
  useToast: () => ({
    ToastContainer: () => null,
  }),
}));

vi.mock('../../lib/auth', () => ({
  isAdmin: () => isAdminMock(),
  isTeacher: () => isTeacherMock(),
  getCurrentUser: () => getCurrentUserMock(),
}));

describe('Groups view', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    isAdminMock.mockReturnValue(true);
    isTeacherMock.mockReturnValue(false);
    getCurrentUserMock.mockReturnValue({ id: 'admin-1' });
    mockCreateGroup.mockResolvedValue({ id: 'group-2' });
    mockListGroups.mockResolvedValue([
      {
        id: 'group-1',
        name: 'grupo-1',
        displayName: 'Grupo 1',
        whitelistCount: 2,
        blockedSubdomainCount: 1,
        blockedPathCount: 0,
        enabled: true,
        visibility: 'private',
      },
    ]);
    mockLibraryListGroups.mockResolvedValue([]);
    mockCloneGroup.mockResolvedValue({ id: 'clone-1', name: 'biblioteca-copia' });
  });

  it('shows create CTA + create-oriented empty-state for a teacher', async () => {
    isAdminMock.mockReturnValue(false);
    isTeacherMock.mockReturnValue(true);
    mockListGroups.mockResolvedValueOnce([]);

    renderGroups();

    expect(
      await screen.findByText('You do not have policies yet. Create one to get started.')
    ).toBeInTheDocument();
    expect(screen.getByRole('button', { name: /\+\s*new\s*group/i })).toBeInTheDocument();
    expect(
      screen.getByRole('button', { name: /\+\s*create\s*my\s*first\s*policy/i })
    ).toBeInTheDocument();
  });

  it('validates required fields before creating a new group', async () => {
    renderGroups();

    await screen.findByText('grupo-1');
    fireEvent.click(screen.getByRole('button', { name: /\+\s*new\s*group/i }));
    fireEvent.click(screen.getByRole('button', { name: 'Create Group' }));

    expect(await screen.findByText('Group name is required')).toBeInTheDocument();
    expect(mockCreateGroup).not.toHaveBeenCalled();
  });

  it('creates a new group, refetches, and closes the modal', async () => {
    renderGroups();

    await screen.findByText('grupo-1');
    fireEvent.click(screen.getByRole('button', { name: /\+\s*new\s*group/i }));

    fireEvent.change(screen.getByLabelText('Name'), {
      target: { value: 'Primaria A' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Create Group' }));

    await waitFor(() => {
      expect(mockCreateGroup).toHaveBeenCalledWith({
        name: 'primaria-a',
        displayName: 'Primaria A',
      });
    });
    expect(mockListGroups).toHaveBeenCalledTimes(2);
    await waitFor(() => {
      expect(screen.queryByText('New Group')).not.toBeInTheDocument();
    });
  });

  it('forwards headerActions into the groups header', async () => {
    renderWithQueryClient(
      <Groups onNavigateToRules={vi.fn()} headerActions={<button>Header Action X</button>} />
    );

    expect(await screen.findByRole('button', { name: 'Header Action X' })).toBeInTheDocument();
  });

  it('clones a library group and routes the user to its rules', async () => {
    const onNavigateToRules = vi.fn();
    mockLibraryListGroups.mockResolvedValueOnce([
      {
        id: 'library-1',
        name: 'biblioteca',
        displayName: 'Biblioteca',
        whitelistCount: 3,
        blockedSubdomainCount: 0,
        blockedPathCount: 1,
        enabled: true,
        visibility: 'instance_public',
      },
    ]);

    renderGroups({ onNavigateToRules });

    await screen.findByText('grupo-1');
    fireEvent.click(screen.getByRole('button', { name: 'Library' }));

    const cloneButton = await screen.findByRole('button', { name: /clone/i });
    fireEvent.click(cloneButton);

    expect(await screen.findByText('Clone: Biblioteca')).toBeInTheDocument();
    const cloneButtons = screen.getAllByRole('button', { name: 'Clone' });
    const confirmCloneButton = cloneButtons.at(-1);
    expect(confirmCloneButton).toBeDefined();
    fireEvent.click(confirmCloneButton as HTMLButtonElement);

    await waitFor(() => {
      expect(mockCloneGroup).toHaveBeenCalledWith({
        sourceGroupId: 'library-1',
        name: 'biblioteca-copia',
        displayName: 'Biblioteca Copia',
      });
    });
    expect(onNavigateToRules).toHaveBeenCalledWith({
      id: 'clone-1',
      name: 'Biblioteca Copia',
    });
  });

  it('opens admins in My groups when they own a group and shows ownership in All groups', async () => {
    mockListGroups.mockResolvedValue([
      {
        id: 'own-group',
        name: 'own-group',
        displayName: 'Own Group',
        whitelistCount: 1,
        blockedSubdomainCount: 0,
        blockedPathCount: 0,
        enabled: true,
        visibility: 'private',
        ownerUserId: 'admin-1',
        ownerName: 'Admin One',
      },
      {
        id: 'foreign-group',
        name: 'foreign-group',
        displayName: 'Foreign Group',
        whitelistCount: 1,
        blockedSubdomainCount: 0,
        blockedPathCount: 0,
        enabled: true,
        visibility: 'private',
        ownerUserId: 'teacher-2',
        ownerName: 'Teacher Two',
      },
      {
        id: 'orphan-group',
        name: 'orphan-group',
        displayName: 'Orphan Group',
        whitelistCount: 1,
        blockedSubdomainCount: 0,
        blockedPathCount: 0,
        enabled: true,
        visibility: 'private',
        ownerUserId: null,
        ownerName: null,
      },
    ]);

    renderGroups();

    const myTab = await screen.findByRole('button', { name: /my groups/i });
    const allTab = screen.getByRole('button', { name: /all groups/i });

    await waitFor(() => {
      expect(myTab).toHaveAttribute('aria-pressed', 'true');
    });
    expect(allTab).toHaveAttribute('aria-pressed', 'false');
    expect(await screen.findByText('own-group')).toBeInTheDocument();
    expect(screen.queryByText('foreign-group')).not.toBeInTheDocument();

    fireEvent.click(allTab);

    expect(allTab).toHaveAttribute('aria-pressed', 'true');
    expect(screen.getByText('foreign-group')).toBeInTheDocument();
    expect(screen.getByText('Teacher Two')).toBeInTheDocument();
    expect(screen.getByText('Yours')).toBeInTheDocument();
    expect(screen.getByText('No author')).toBeInTheDocument();
  });

  it('opens admins with no own groups in All groups and offers a create CTA in empty My groups', async () => {
    mockListGroups.mockResolvedValueOnce([
      {
        id: 'foreign-group',
        name: 'foreign-group',
        displayName: 'Foreign Group',
        whitelistCount: 1,
        blockedSubdomainCount: 0,
        blockedPathCount: 0,
        enabled: true,
        visibility: 'private',
        ownerUserId: 'teacher-2',
        ownerName: 'Teacher Two',
      },
    ]);

    renderGroups();

    const allTab = await screen.findByRole('button', { name: /all groups/i });
    await waitFor(() => {
      expect(allTab).toHaveAttribute('aria-pressed', 'true');
    });
    expect(await screen.findByText('foreign-group')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: /my groups/i }));

    expect(
      screen.getByText('You do not have your own groups yet. Create one to get started.')
    ).toBeInTheDocument();
    expect(
      screen.getByRole('button', { name: /\+\s*create\s*my\s*first\s*group/i })
    ).toBeInTheDocument();
  });

  it('keeps two tabs for teachers', async () => {
    isAdminMock.mockReturnValue(false);
    isTeacherMock.mockReturnValue(true);

    renderGroups();

    await screen.findByText('grupo-1');
    expect(screen.getByRole('button', { name: /my groups/i })).toBeInTheDocument();
    expect(screen.getByRole('button', { name: /library/i })).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: /all groups/i })).not.toBeInTheDocument();
  });
});
