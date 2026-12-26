import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { isAdmin } from '../lib/auth';
import { toClassroomsFromModels } from '../lib/classrooms';
import { selectFilteredClassroomsFromModels, sortFavoritesFirst } from '../lib/classroom-selectors';
import { trpc } from '../lib/trpc';
import { reportError } from '../lib/reportError';
import { getGroupLabel } from '../lib/groups';
import { useAllowedGroups } from './useAllowedGroups';
import { useClassroomListModelsQuery } from './useClassroomsList';
import { useFavoriteClassrooms } from './useFavoriteClassrooms';
import { useListDetailSelection } from './useListDetailSelection';
import { useNormalizedSearch } from './useNormalizedSearch';
import { useT } from '../i18n/product-i18n';
import type { Classroom } from '../types';

const NO_CLASSROOMS: Classroom[] = [];

interface UseClassroomsViewModelOptions {
  initialSelectedClassroomId?: string | null;
}

export function useClassroomsViewModel({
  initialSelectedClassroomId = null,
}: UseClassroomsViewModelOptions = {}) {
  const t = useT();
  const [searchQuery, setSearchQuery] = useState('');
  const [showNewModal, setShowNewModal] = useState(false);
  const [showDeleteConfirm, setShowDeleteConfirm] = useState(false);
  const [newName, setNewName] = useState('');
  const [newGroup, setNewGroup] = useState('');
  const [newError, setNewError] = useState('');
  const [saving, setSaving] = useState(false);
  const [deleting, setDeleting] = useState(false);
  const [bulkRemoval, setBulkRemoval] = useState<'decommission' | 'forget' | null>(null);
  const [deleteError, setDeleteError] = useState<string | null>(null);

  const normalizedSearchQuery = useNormalizedSearch(searchQuery);
  const admin = isAdmin();
  const classroomsQuery = useClassroomListModelsQuery();

  const {
    groups: allowedGroups,
    groupById,
    options: groupOptions,
    isLoading: groupsLoading,
    error: groupsQueryError,
    refetch: refetchGroups,
  } = useAllowedGroups();
  const classroomModels = classroomsQuery.data;
  const loadingError = classroomsQuery.error;

  const {
    loading: favoritesLoading,
    favoriteIds,
    isFavorite,
    toggleFavorite,
  } = useFavoriteClassrooms();

  const filteredClassrooms = useMemo(
    () =>
      sortFavoritesFirst(
        selectFilteredClassroomsFromModels(classroomModels, normalizedSearchQuery),
        favoriteIds
      ),
    [classroomModels, normalizedSearchQuery, favoriteIds]
  );

  // A search filter stays unless it hides the classroom that was asked for.
  const handledRequestRef = useRef<string | null>(null);
  useEffect(() => {
    if (initialSelectedClassroomId === handledRequestRef.current) return;
    handledRequestRef.current = initialSelectedClassroomId;
    if (
      initialSelectedClassroomId !== null &&
      !filteredClassrooms.some((classroom) => classroom.id === initialSelectedClassroomId)
    ) {
      setSearchQuery('');
    }
  }, [initialSelectedClassroomId, filteredClassrooms]);

  const {
    selectedId: selectedClassroomId,
    selectedItem: selectedClassroom,
    setSelectedId: setSelectedClassroomId,
  } = useListDetailSelection(favoritesLoading ? NO_CLASSROOMS : filteredClassrooms, {
    initialSelectedId: initialSelectedClassroomId,
  });

  const allowedGroupsError = groupsQueryError ? t('classroomsViewModel.error.unableToLoad') : null;
  const isInitialLoading = classroomsQuery.loading || groupsLoading || favoritesLoading;
  const loadError = loadingError ?? allowedGroupsError;
  // The whole list, only while it can be trusted to tell that a classroom does not exist.
  const loadedClassrooms =
    isInitialLoading || loadError || classroomsQuery.fetching ? null : classroomModels;

  const calendarGroupsForDisplay = useMemo(
    () =>
      allowedGroups.map((group) => ({
        id: group.id,
        displayName: getGroupLabel(group),
      })),
    [allowedGroups]
  );

  const refetchClassroomModels = classroomsQuery.refetchClassrooms;
  const refetchClassrooms = useCallback(
    async () => toClassroomsFromModels(await refetchClassroomModels()),
    [refetchClassroomModels]
  );

  const retryLoad = useCallback(() => {
    void refetchGroups();
    void refetchClassrooms();
  }, [refetchClassrooms, refetchGroups]);

  const openNewModal = useCallback(() => {
    setNewName('');
    setNewGroup('');
    setNewError('');
    setShowNewModal(true);
  }, []);

  const closeNewModal = useCallback(() => {
    if (saving) {
      return;
    }

    setShowNewModal(false);
  }, [saving]);

  const setNewNameValue = useCallback((value: string) => {
    setNewName(value);
    setNewError('');
  }, []);

  const handleCreateClassroom = useCallback(async (): Promise<string | null> => {
    if (!newName.trim()) {
      setNewError(t('classroomsViewModel.error.nameRequired'));
      return null;
    }

    try {
      setSaving(true);
      setNewError('');
      const created = await trpc.classrooms.create.mutate({
        name: newName.trim(),
        defaultGroupId: newGroup || undefined,
      });
      const updated = await refetchClassrooms();
      const createdClassroom = updated.find((classroom) => classroom.id === created.id);
      if (createdClassroom) {
        setSearchQuery('');
        setSelectedClassroomId(createdClassroom.id);
      }
      setNewName('');
      setNewGroup('');
      setShowNewModal(false);
      return createdClassroom?.id ?? null;
    } catch (err) {
      reportError('Failed to create classroom:', err);
      setNewError(t('classroomsViewModel.error.unableToCreate'));
      return null;
    } finally {
      setSaving(false);
    }
  }, [newName, newGroup, refetchClassrooms, setSelectedClassroomId]);

  const openDeleteConfirm = useCallback(() => {
    setDeleteError(null);
    setShowDeleteConfirm(true);
  }, []);

  const closeDeleteConfirm = useCallback(() => {
    if (deleting || bulkRemoval !== null) {
      return;
    }

    setShowDeleteConfirm(false);
    setDeleteError(null);
  }, [bulkRemoval, deleting]);

  const handleDeleteClassroom = useCallback(async () => {
    if (!selectedClassroom) {
      return;
    }

    try {
      setDeleting(true);
      setDeleteError(null);
      await trpc.classrooms.delete.mutate({ id: selectedClassroom.id });
      const updated = await refetchClassrooms();
      setSelectedClassroomId(updated[0]?.id ?? null);
      setShowDeleteConfirm(false);
    } catch (err) {
      reportError('Failed to delete classroom:', err);
      // A machine can enroll between rendering the dialog and confirming the
      // delete. Refreshing surfaces the new count so the dialog switches to the
      // bulk-removal variant instead of failing silently.
      await refetchClassrooms().catch(() => undefined);
      setDeleteError(t('classrooms.dialog.deleteClassroom.error'));
    } finally {
      setDeleting(false);
    }
  }, [selectedClassroom, refetchClassrooms, setSelectedClassroomId, t]);

  const runBulkRemoval = useCallback(
    async (
      action: 'decommission' | 'forget',
      mutate: (input: { classroomId: string }) => Promise<unknown>
    ) => {
      if (!selectedClassroom || bulkRemoval !== null) {
        return;
      }

      try {
        setBulkRemoval(action);
        setDeleteError(null);
        await mutate({ classroomId: selectedClassroom.id });
        await refetchClassrooms();
        setShowDeleteConfirm(false);
      } catch (err) {
        reportError('Failed to remove classroom machines:', err);
        await refetchClassrooms().catch(() => undefined);
        setDeleteError(t('classrooms.dialog.deleteClassroom.bulkError'));
      } finally {
        setBulkRemoval(null);
      }
    },
    [selectedClassroom, bulkRemoval, refetchClassrooms, t]
  );

  const decommissionAllMachines = useCallback(
    () =>
      runBulkRemoval('decommission', (input) =>
        trpc.classrooms.requestClassroomMachinesDecommission.mutate(input)
      ),
    [runBulkRemoval]
  );

  const forgetAllMachines = useCallback(
    () =>
      runBulkRemoval('forget', (input) => trpc.classrooms.forgetClassroomMachines.mutate(input)),
    [runBulkRemoval]
  );

  return {
    admin,
    allowedGroups,
    groupById,
    groupOptions,
    calendarGroupsForDisplay,
    filteredClassrooms,
    loadedClassrooms,
    isFavoriteClassroom: isFavorite,
    toggleFavoriteClassroom: toggleFavorite,
    isInitialLoading,
    loadError,
    searchQuery,
    setSearchQuery,
    selectedClassroom,
    selectedClassroomId,
    setSelectedClassroomId,
    refetchClassrooms,
    retryLoad,
    newModal: {
      isOpen: showNewModal,
      saving,
      newName,
      newGroup,
      newError,
      open: openNewModal,
      close: closeNewModal,
      setName: setNewNameValue,
      setGroup: setNewGroup,
      create: handleCreateClassroom,
    },
    deleteDialog: {
      isOpen: showDeleteConfirm,
      deleting,
      bulkAction: bulkRemoval,
      error: deleteError,
      open: openDeleteConfirm,
      close: closeDeleteConfirm,
      confirm: handleDeleteClassroom,
      decommissionAll: decommissionAllMachines,
      forgetAll: forgetAllMachines,
    },
  };
}
