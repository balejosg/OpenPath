import { beforeEach, describe, expect, it, vi } from 'vitest';
import { act, waitFor } from '@testing-library/react';
import { renderHookWithQueryClient } from '../../test-utils/query';
import { useGroupsViewModel } from '../useGroupsViewModel';

const { mockLibraryList } = vi.hoisted(() => ({
  mockLibraryList: vi.fn(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    groups: {
      libraryList: { query: mockLibraryList },
      create: { mutate: vi.fn() },
      update: { mutate: vi.fn() },
      clone: { mutate: vi.fn() },
    },
  },
}));

// Import the mocked module so tests can drive create/clone rejection scenarios.
import { trpc } from '../../lib/trpc';

const { isAdminMock, isTeacherMock } = vi.hoisted(() => ({
  isAdminMock: vi.fn(() => true),
  isTeacherMock: vi.fn(() => false),
}));

vi.mock('../../lib/auth', () => ({
  isAdmin: () => isAdminMock(),
  isTeacher: () => isTeacherMock(),
}));

vi.mock('../useAllowedGroups', () => ({
  useAllowedGroups: () => ({
    groups: [
      {
        id: 'group-1',
        name: 'grupo-1',
        displayName: 'Grupo 1',
        whitelistCount: 1,
        blockedSubdomainCount: 0,
        blockedPathCount: 0,
        enabled: true,
        visibility: 'private',
      },
    ],
    ownGroups: [],
    otherGroups: [],
    currentUserId: 'admin-1',
    ownGroupIds: new Set<string>(),
    groupById: new Map(),
    isLoading: false,
    error: null,
    refetch: vi.fn(),
  }),
}));

vi.mock('../../lib/reportError', () => ({
  reportError: vi.fn(),
}));

describe('useGroupsViewModel', () => {
  beforeEach(() => {
    vi.mocked(trpc.groups.create.mutate).mockClear();
    vi.mocked(trpc.groups.clone.mutate).mockClear();
    isAdminMock.mockReturnValue(true);
    isTeacherMock.mockReturnValue(false);
  });

  it('lets a teacher create groups without any capability flag', () => {
    isAdminMock.mockReturnValue(false);
    isTeacherMock.mockReturnValue(true);

    const { result } = renderHookWithQueryClient(() =>
      useGroupsViewModel({ onNavigateToRules: vi.fn() })
    );

    expect(result.current.canCreateGroups).toBe(true);
    expect(result.current.teacherCanCreateGroups).toBe(true);
  });

  it('loads library groups and opens clone modal with derived defaults', async () => {
    mockLibraryList.mockResolvedValueOnce([
      {
        id: 'library-1',
        name: 'biblioteca',
        displayName: 'Biblioteca',
        whitelistCount: 2,
        blockedSubdomainCount: 0,
        blockedPathCount: 0,
        enabled: true,
        visibility: 'instance_public',
      },
    ]);

    const { result } = renderHookWithQueryClient(() =>
      useGroupsViewModel({ onNavigateToRules: vi.fn() })
    );

    act(() => {
      result.current.setActiveView('library');
    });

    await waitFor(() => {
      expect(result.current.groups[0]?.id).toBe('library-1');
    });

    act(() => {
      result.current.openCloneModal('library-1');
    });

    expect(result.current.cloneSource?.id).toBe('library-1');
    expect(result.current.cloneDisplayName).toBe('Biblioteca Copia');
  });

  it('keeps spaces in the visible name and derives the identifier from it', async () => {
    const { result } = renderHookWithQueryClient(() =>
      useGroupsViewModel({ onNavigateToRules: vi.fn() })
    );

    act(() => {
      result.current.setNewGroupName('  1º ESO A  ');
    });

    await act(async () => {
      await result.current.handleCreateGroup();
    });

    expect(trpc.groups.create.mutate).toHaveBeenCalledWith({
      name: '1o-eso-a',
      displayName: '1º ESO A',
    });
    expect(result.current.newGroupError).toBe('');
  });

  it('falls back to a generated identifier when the name has no slug characters', async () => {
    const { result } = renderHookWithQueryClient(() =>
      useGroupsViewModel({ onNavigateToRules: vi.fn() })
    );

    act(() => {
      result.current.setNewGroupName('===');
    });

    await act(async () => {
      await result.current.handleCreateGroup();
    });

    expect(trpc.groups.create.mutate).toHaveBeenCalledWith({
      name: expect.stringMatching(/^group-[a-z0-9]+$/) as unknown as string,
      displayName: '===',
    });
  });

  it('retries with a numeric suffix when the derived identifier already exists', async () => {
    vi.mocked(trpc.groups.create.mutate)
      .mockRejectedValueOnce({ data: { code: 'CONFLICT' } })
      .mockRejectedValueOnce({ data: { code: 'CONFLICT' } });

    const { result } = renderHookWithQueryClient(() =>
      useGroupsViewModel({ onNavigateToRules: vi.fn() })
    );

    act(() => {
      result.current.setNewGroupName('Nuevo Grupo');
    });

    await act(async () => {
      await result.current.handleCreateGroup();
    });

    expect(vi.mocked(trpc.groups.create.mutate).mock.calls.map((call) => call[0])).toEqual([
      { name: 'nuevo-grupo', displayName: 'Nuevo Grupo' },
      { name: 'nuevo-grupo-2', displayName: 'Nuevo Grupo' },
      { name: 'nuevo-grupo-3', displayName: 'Nuevo Grupo' },
    ]);
    expect(result.current.newGroupError).toBe('');
  });

  it('surfaces a fallback error on create failure and clears it when the name changes', async () => {
    vi.mocked(trpc.groups.create.mutate).mockRejectedValueOnce(new Error('boom'));

    const { result } = renderHookWithQueryClient(() =>
      useGroupsViewModel({ onNavigateToRules: vi.fn() })
    );

    act(() => {
      result.current.setNewGroupName('Otro Grupo');
    });

    await act(async () => {
      await result.current.handleCreateGroup();
    });

    expect(result.current.newGroupError).toBe('Unable to create group. Try again.');

    act(() => {
      result.current.handleNewGroupNameChange('Fresh Name');
    });

    expect(result.current.newGroupName).toBe('Fresh Name');
    expect(result.current.newGroupError).toBe('');
  });

  it('derives the clone identifier from the visible name', async () => {
    mockLibraryList.mockResolvedValueOnce([
      {
        id: 'library-1',
        name: 'biblioteca',
        displayName: 'Biblioteca',
        whitelistCount: 2,
        blockedSubdomainCount: 0,
        blockedPathCount: 0,
        enabled: true,
        visibility: 'instance_public',
      },
    ]);

    const { result } = renderHookWithQueryClient(() =>
      useGroupsViewModel({ onNavigateToRules: vi.fn() })
    );

    act(() => {
      result.current.setActiveView('library');
    });

    await waitFor(() => {
      expect(result.current.groups[0]?.id).toBe('library-1');
    });

    act(() => {
      result.current.openCloneModal('library-1');
    });

    act(() => {
      result.current.setCloneDisplayName('Biblioteca de 2º');
    });

    await act(async () => {
      await result.current.handleCloneGroup();
    });

    expect(trpc.groups.clone.mutate).toHaveBeenCalledWith({
      sourceGroupId: 'library-1',
      name: 'biblioteca-de-2o',
      displayName: 'Biblioteca de 2º',
    });
  });

  it('surfaces a fallback error on clone failure and clears it as the name fields change', async () => {
    mockLibraryList.mockResolvedValueOnce([
      {
        id: 'library-1',
        name: 'biblioteca',
        displayName: 'Biblioteca',
        whitelistCount: 2,
        blockedSubdomainCount: 0,
        blockedPathCount: 0,
        enabled: true,
        visibility: 'instance_public',
      },
    ]);
    vi.mocked(trpc.groups.clone.mutate).mockRejectedValueOnce(new Error('boom'));

    const { result } = renderHookWithQueryClient(() =>
      useGroupsViewModel({ onNavigateToRules: vi.fn() })
    );

    act(() => {
      result.current.setActiveView('library');
    });

    await waitFor(() => {
      expect(result.current.groups[0]?.id).toBe('library-1');
    });

    act(() => {
      result.current.openCloneModal('library-1');
    });

    await act(async () => {
      await result.current.handleCloneGroup();
    });

    expect(result.current.cloneError).toBe('Unable to clone group. Try again.');

    act(() => {
      result.current.handleCloneDisplayNameChange('Nuevo Nombre');
    });
    expect(result.current.cloneError).toBe('');
    expect(result.current.cloneDisplayName).toBe('Nuevo Nombre');
  });

  it('opens and closes the clone modal, resetting clone state', async () => {
    mockLibraryList.mockResolvedValueOnce([
      {
        id: 'library-1',
        name: 'biblioteca',
        displayName: 'Biblioteca',
        whitelistCount: 2,
        blockedSubdomainCount: 0,
        blockedPathCount: 0,
        enabled: true,
        visibility: 'instance_public',
      },
    ]);

    const { result } = renderHookWithQueryClient(() =>
      useGroupsViewModel({ onNavigateToRules: vi.fn() })
    );

    act(() => {
      result.current.setActiveView('library');
    });

    await waitFor(() => {
      expect(result.current.groups[0]?.id).toBe('library-1');
    });

    act(() => {
      result.current.openCloneModal('library-1');
    });

    expect(result.current.cloneSource?.id).toBe('library-1');

    act(() => {
      result.current.closeCloneModal();
    });

    expect(result.current.cloneSource).toBeNull();
    expect(result.current.showCloneModal).toBe(false);
    expect(result.current.cloneError).toBe('');
  });

  it('refetches the active view for both my groups and library', async () => {
    const { result } = renderHookWithQueryClient(() =>
      useGroupsViewModel({ onNavigateToRules: vi.fn() })
    );

    await act(async () => {
      await result.current.refetchActiveView();
    });

    act(() => {
      result.current.setActiveView('library');
    });

    await act(async () => {
      await result.current.refetchActiveView();
    });

    expect(result.current.activeView).toBe('library');
  });
});
