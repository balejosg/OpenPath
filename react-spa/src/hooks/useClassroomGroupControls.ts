import { useCallback, useMemo, useState } from 'react';
import type { Classroom } from '../types';
import {
  CLASSROOM_UNRESTRICTED_SELECT_VALUE,
  resolveClassroomGroupSelectState,
  resolveGroupDisplayName,
  resolveGroupLike,
  type GroupLike,
} from '../components/groups/GroupLabel';
import { useClassroomConfigActions } from './useClassroomConfigActions';
import { useT } from '../i18n/product-i18n';

export function useClassroomGroupControls(params: {
  admin: boolean;
  selectedClassroom: Classroom | null;
  groupById: ReadonlyMap<string, GroupLike>;
  refetchClassrooms: () => Promise<Classroom[]>;
  setSelectedClassroom: (classroom: Classroom | null) => void;
}) {
  const t = useT();
  const { admin, selectedClassroom, groupById, refetchClassrooms, setSelectedClassroom } = params;
  const [activeGroupOverwriteConfirm, setActiveGroupOverwriteConfirm] = useState<{
    classroomId: string;
    currentGroupId: string;
    nextGroupId: string | null;
  } | null>(null);
  const [activeGroupOverwriteLoading, setActiveGroupOverwriteLoading] = useState(false);

  const {
    classroomConfigError,
    handleGroupChange,
    handleDefaultGroupChange,
    handleCaptivePortalDomainsChange,
  } = useClassroomConfigActions({
    selectedClassroom,
    refetchClassrooms,
    setSelectedClassroom,
  });

  const {
    source: selectedClassroomSource,
    activeGroupValue: activeGroupSelectValue,
    defaultGroupValue: defaultGroupSelectValue,
  } = useMemo(
    () =>
      resolveClassroomGroupSelectState({
        classroom: selectedClassroom ?? null,
        admin,
      }),
    [selectedClassroom, admin]
  );

  const resolveGroupName = useCallback(
    (groupId: string | null) =>
      groupId === CLASSROOM_UNRESTRICTED_SELECT_VALUE
        ? t('groups.label.unrestricted')
        : resolveGroupDisplayName({
            groupId,
            group:
              selectedClassroom?.currentGroupId === groupId
                ? resolveGroupLike({
                    groupId,
                    groupById,
                    displayName: selectedClassroom.currentGroupDisplayName,
                  })
                : groupId
                  ? (groupById.get(groupId) ?? null)
                  : null,
            source: groupId ? 'manual' : 'none',
            revealUnknownId: admin,
            noneLabel: t('classroomGroupControls.noActiveGroup'),
            t,
          }),
    [admin, groupById, selectedClassroom, t]
  );

  const requestActiveGroupChange = useCallback(
    (next: string) => {
      if (!selectedClassroom) {
        return;
      }

      const currentActiveGroupId = selectedClassroom.activeGroup ?? null;
      const nextGroupId = next || null;

      if (currentActiveGroupId && currentActiveGroupId !== nextGroupId) {
        setActiveGroupOverwriteConfirm({
          classroomId: selectedClassroom.id,
          currentGroupId: currentActiveGroupId,
          nextGroupId,
        });
        return;
      }

      void handleGroupChange(next);
    },
    [selectedClassroom, handleGroupChange]
  );

  const closeActiveGroupOverwriteConfirm = useCallback(() => {
    if (activeGroupOverwriteLoading) {
      return;
    }

    setActiveGroupOverwriteConfirm(null);
  }, [activeGroupOverwriteLoading]);

  /** Closes the confirmation even while it applies; the change itself goes on. */
  const dismissActiveGroupOverwriteConfirm = useCallback(() => {
    setActiveGroupOverwriteConfirm(null);
  }, []);

  const confirmActiveGroupOverwrite = useCallback(async () => {
    if (!activeGroupOverwriteConfirm) {
      return;
    }

    if (selectedClassroom?.id !== activeGroupOverwriteConfirm.classroomId) {
      setActiveGroupOverwriteConfirm(null);
      return;
    }

    setActiveGroupOverwriteLoading(true);
    try {
      await handleGroupChange(activeGroupOverwriteConfirm.nextGroupId);
      setActiveGroupOverwriteConfirm(null);
    } finally {
      setActiveGroupOverwriteLoading(false);
    }
  }, [activeGroupOverwriteConfirm, handleGroupChange, selectedClassroom?.id]);

  return {
    activeGroupOverwriteConfirm,
    activeGroupOverwriteLoading,
    activeGroupSelectValue,
    classroomConfigError,
    confirmActiveGroupOverwrite,
    defaultGroupSelectValue,
    handleDefaultGroupChange,
    handleCaptivePortalDomainsChange,
    requestActiveGroupChange,
    resolveGroupName,
    selectedClassroomSource,
    closeActiveGroupOverwriteConfirm,
    dismissActiveGroupOverwriteConfirm,
  };
}
