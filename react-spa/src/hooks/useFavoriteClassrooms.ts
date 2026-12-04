import { useCallback, useEffect, useMemo } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';

import { trpc } from '../lib/trpc';
import { reportError } from '../lib/reportError';

export const FAVORITE_CLASSROOMS_QUERY_KEY = ['classrooms.favorites'] as const;

const EMPTY_IDS: readonly string[] = [];

interface SetFavoriteInput {
  classroomId: string;
  favorite: boolean;
}

export interface UseFavoriteClassroomsResult {
  /** True only until the first load settles (success or error). */
  loading: boolean;
  favoriteIds: ReadonlySet<string>;
  isFavorite: (classroomId: string) => boolean;
  toggleFavorite: (classroomId: string) => void;
}

/**
 * Per-user favorite classrooms, stored server-side so they follow the user across
 * devices. A failed load degrades to "no favorites" instead of blocking the lists.
 */
export function useFavoriteClassrooms(): UseFavoriteClassroomsResult {
  const queryClient = useQueryClient();

  const query = useQuery({
    queryKey: FAVORITE_CLASSROOMS_QUERY_KEY,
    queryFn: async () => (await trpc.classrooms.listFavorites.query()).classroomIds,
    staleTime: 60 * 1000,
    retry: 1,
  });

  useEffect(() => {
    if (query.error) {
      reportError('Failed to fetch favorite classrooms:', query.error);
    }
  }, [query.error]);

  const ids = query.data ?? EMPTY_IDS;
  const favoriteIds = useMemo(() => new Set(ids), [ids]);

  const mutation = useMutation({
    mutationFn: async (input: SetFavoriteInput) =>
      (await trpc.classrooms.setFavorite.mutate(input)).classroomIds,
    onMutate: async ({ classroomId, favorite }: SetFavoriteInput) => {
      await queryClient.cancelQueries({ queryKey: FAVORITE_CLASSROOMS_QUERY_KEY });
      const previous = queryClient.getQueryData<string[]>(FAVORITE_CLASSROOMS_QUERY_KEY);
      const base = (previous ?? []).filter((id) => id !== classroomId);
      queryClient.setQueryData<string[]>(
        FAVORITE_CLASSROOMS_QUERY_KEY,
        favorite ? [...base, classroomId] : base
      );
      return { previous };
    },
    onError: (error, _input, context) => {
      queryClient.setQueryData(FAVORITE_CLASSROOMS_QUERY_KEY, context?.previous);
      reportError('Failed to update favorite classroom:', error);
    },
    onSuccess: (classroomIds) => {
      queryClient.setQueryData(FAVORITE_CLASSROOMS_QUERY_KEY, classroomIds);
    },
  });

  const { mutate } = mutation;
  const isFavorite = useCallback(
    (classroomId: string) => favoriteIds.has(classroomId),
    [favoriteIds]
  );
  const toggleFavorite = useCallback(
    (classroomId: string) => {
      mutate({ classroomId, favorite: !favoriteIds.has(classroomId) });
    },
    [favoriteIds, mutate]
  );

  return { loading: query.isPending, favoriteIds, isFavorite, toggleFavorite };
}
