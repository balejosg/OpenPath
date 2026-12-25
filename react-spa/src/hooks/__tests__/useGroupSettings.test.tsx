import { act, renderHook, waitFor } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { useGroupSettings } from '../useGroupSettings';
import { OpenPathI18nProvider } from '../../i18n/product-i18n';

const mockRefetch = vi.fn().mockResolvedValue(undefined);
const mockUpdate = vi.fn();
const mockDeletionStatus = vi.fn();
const mockDelete = vi.fn();
const groupById = new Map([
  [
    'group-1',
    {
      id: 'group-1',
      name: 'grupo-1',
      displayName: 'Grupo 1',
      enabled: true,
      visibility: 'private',
    },
  ],
]);

vi.mock('../useAllowedGroups', () => ({
  useAllowedGroups: () => ({ groupById, refetch: mockRefetch }),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    groups: {
      update: { mutate: (input: unknown): unknown => mockUpdate(input) },
      deletionStatus: { query: (input: unknown): unknown => mockDeletionStatus(input) },
      delete: { mutate: (input: unknown): unknown => mockDelete(input) },
    },
  },
}));

describe('useGroupSettings', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockUpdate.mockResolvedValue(undefined);
    mockDeletionStatus.mockResolvedValue({ canDelete: true, usages: [] });
    mockDelete.mockResolvedValue({ deleted: true });
  });

  it('exposes metadata from the allowed groups cache when active', () => {
    const { result } = renderHook(() => useGroupSettings({ groupId: 'group-1', active: true }));
    expect(result.current.metadata).toEqual({
      slug: 'grupo-1',
      displayName: 'Grupo 1',
      status: 'Active',
      visibility: 'private',
    });
  });

  it('returns null metadata when inactive (read-only)', () => {
    const { result } = renderHook(() => useGroupSettings({ groupId: 'group-1', active: false }));
    expect(result.current.metadata).toBeNull();
  });

  it('open() seeds the form; save() calls update + refetch and closes', async () => {
    const { result } = renderHook(() => useGroupSettings({ groupId: 'group-1', active: true }));

    act(() => result.current.open());
    expect(result.current.isOpen).toBe(true);
    expect(result.current.description).toBe('Grupo 1');
    expect(result.current.status).toBe('Active');

    act(() => result.current.setStatus('Inactive'));
    await act(async () => {
      await result.current.save();
    });

    expect(mockUpdate).toHaveBeenCalledWith({
      id: 'group-1',
      displayName: 'Grupo 1',
      enabled: false,
      visibility: 'private',
    });
    expect(mockRefetch).toHaveBeenCalled();
    expect(result.current.isOpen).toBe(false);
    expect(result.current.error).toBeNull();
  });

  it('surfaces a friendly error and keeps the drawer open when update fails', async () => {
    mockUpdate.mockRejectedValueOnce({ data: { code: 'BAD_REQUEST' } });
    const { result } = renderHook(() => useGroupSettings({ groupId: 'group-1', active: true }));

    act(() => result.current.open());
    await act(async () => {
      await result.current.save();
    });

    await waitFor(() =>
      expect(result.current.error).toBe('Review the group settings before saving.')
    );
    expect(result.current.isOpen).toBe(true);
  });

  it.each([
    ['BAD_REQUEST', 'Revisa los ajustes del grupo antes de guardar.'],
    ['FORBIDDEN', 'No tienes permiso para modificar este grupo.'],
    ['INTERNAL_SERVER_ERROR', 'No se pudo actualizar el grupo. Inténtalo de nuevo.'],
  ])('translates the %s save error', async (code, message) => {
    localStorage.setItem('openpath.locale', 'es');
    try {
      mockUpdate.mockRejectedValueOnce({ data: { code } });
      const { result } = renderHook(() => useGroupSettings({ groupId: 'group-1', active: true }), {
        wrapper: OpenPathI18nProvider,
      });

      act(() => result.current.open());
      await act(async () => {
        await result.current.save();
      });

      expect(result.current.error).toBe(message);
    } finally {
      localStorage.removeItem('openpath.locale');
    }
  });

  it('loads the deletion status when opened', async () => {
    mockDeletionStatus.mockResolvedValueOnce({
      canDelete: true,
      usages: [{ classroomId: 'c1', classroomName: 'Aula 3', reasons: ['default'] }],
    });
    const { result } = renderHook(() => useGroupSettings({ groupId: 'group-1', active: true }));

    act(() => result.current.open());

    await waitFor(() =>
      expect(result.current.deletion).toEqual({
        kind: 'ready',
        canDelete: true,
        usages: [{ classroomId: 'c1', classroomName: 'Aula 3', reasons: ['default'] }],
      })
    );
    expect(mockDeletionStatus).toHaveBeenCalledWith({ id: 'group-1' });
  });

  it('hides deletion when the status cannot be loaded', async () => {
    mockDeletionStatus.mockRejectedValueOnce(new Error('not found'));
    const { result } = renderHook(() => useGroupSettings({ groupId: 'group-1', active: true }));

    act(() => result.current.open());

    await waitFor(() => expect(result.current.deletion).toEqual({ kind: 'unavailable' }));
  });

  it('deletes the group, refetches, closes and notifies the caller', async () => {
    const onDeleted = vi.fn();
    const { result } = renderHook(() =>
      useGroupSettings({ groupId: 'group-1', active: true, onDeleted })
    );

    act(() => result.current.open());
    await act(async () => {
      await result.current.deleteGroup();
    });

    expect(mockDelete).toHaveBeenCalledWith({ id: 'group-1' });
    expect(mockRefetch).toHaveBeenCalled();
    expect(result.current.isOpen).toBe(false);
    expect(onDeleted).toHaveBeenCalled();
  });

  it('reports in-use and reloads the usages when the server refuses the delete', async () => {
    mockDelete.mockRejectedValueOnce({ data: { code: 'CONFLICT' } });
    const onDeleted = vi.fn();
    const { result } = renderHook(() =>
      useGroupSettings({ groupId: 'group-1', active: true, onDeleted })
    );

    act(() => result.current.open());
    await act(async () => {
      await result.current.deleteGroup();
    });

    expect(result.current.deleteError).toBe('in-use');
    expect(result.current.isOpen).toBe(true);
    expect(onDeleted).not.toHaveBeenCalled();
    await waitFor(() => expect(mockDeletionStatus).toHaveBeenCalledTimes(2));
  });

  it('reports forbidden when the user did not create the group', async () => {
    mockDelete.mockRejectedValueOnce({ data: { code: 'FORBIDDEN' } });
    const { result } = renderHook(() => useGroupSettings({ groupId: 'group-1', active: true }));

    act(() => result.current.open());
    await act(async () => {
      await result.current.deleteGroup();
    });

    expect(result.current.deleteError).toBe('forbidden');
  });
});
