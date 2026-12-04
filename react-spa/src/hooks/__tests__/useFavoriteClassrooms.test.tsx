import { act, waitFor } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { useFavoriteClassrooms } from '../useFavoriteClassrooms';
import { renderHookWithQueryClient } from '../../test-utils/query';

const { mockListFavorites, mockSetFavorite, mockReportError } = vi.hoisted(() => ({
  mockListFavorites: vi.fn(),
  mockSetFavorite: vi.fn(),
  mockReportError: vi.fn(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    classrooms: {
      listFavorites: { query: (): unknown => mockListFavorites() },
      setFavorite: { mutate: (input: unknown): unknown => mockSetFavorite(input) },
    },
  },
}));

vi.mock('../../lib/reportError', () => ({
  reportError: mockReportError,
}));

describe('useFavoriteClassrooms', () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('loads favorites and toggles them on and off', async () => {
    mockListFavorites.mockResolvedValue({ classroomIds: ['classroom-1'] });
    mockSetFavorite
      .mockResolvedValueOnce({ classroomIds: ['classroom-1', 'classroom-2'] })
      .mockResolvedValueOnce({ classroomIds: ['classroom-2'] });

    const { result } = renderHookWithQueryClient(() => useFavoriteClassrooms());

    await waitFor(() => {
      expect(result.current.loading).toBe(false);
    });
    expect(result.current.isFavorite('classroom-1')).toBe(true);
    expect(result.current.isFavorite('classroom-2')).toBe(false);

    act(() => {
      result.current.toggleFavorite('classroom-2');
    });
    await waitFor(() => {
      expect(result.current.isFavorite('classroom-2')).toBe(true);
    });
    expect(mockSetFavorite).toHaveBeenLastCalledWith({
      classroomId: 'classroom-2',
      favorite: true,
    });

    act(() => {
      result.current.toggleFavorite('classroom-1');
    });
    await waitFor(() => {
      expect(result.current.isFavorite('classroom-1')).toBe(false);
    });
    expect(mockSetFavorite).toHaveBeenLastCalledWith({
      classroomId: 'classroom-1',
      favorite: false,
    });
    expect([...result.current.favoriteIds]).toEqual(['classroom-2']);
  });

  it('rolls back the optimistic update when saving fails', async () => {
    mockListFavorites.mockResolvedValue({ classroomIds: [] });
    mockSetFavorite.mockRejectedValue(new Error('boom'));

    const { result } = renderHookWithQueryClient(() => useFavoriteClassrooms());
    await waitFor(() => {
      expect(result.current.loading).toBe(false);
    });

    act(() => {
      result.current.toggleFavorite('classroom-1');
    });

    await waitFor(() => {
      expect(mockReportError).toHaveBeenCalledWith(
        'Failed to update favorite classroom:',
        expect.any(Error)
      );
    });
    expect(result.current.isFavorite('classroom-1')).toBe(false);
  });

  it('degrades to no favorites when loading fails', async () => {
    mockListFavorites.mockRejectedValue(new Error('No such procedure'));

    const { result } = renderHookWithQueryClient(() => useFavoriteClassrooms());

    await waitFor(
      () => {
        expect(result.current.loading).toBe(false);
      },
      { timeout: 5000 }
    );
    expect(result.current.favoriteIds.size).toBe(0);
    expect(mockReportError).toHaveBeenCalledWith(
      'Failed to fetch favorite classrooms:',
      expect.any(Error)
    );
  });
});
