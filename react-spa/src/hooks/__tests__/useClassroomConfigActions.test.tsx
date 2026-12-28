import { act, renderHook } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Classroom } from '../../types';
import { CLASSROOM_UNRESTRICTED_SELECT_VALUE } from '../../components/groups/GroupLabel';
import { PRODUCT_LOCALE_STORAGE_KEY } from '../../i18n/product-i18n';
import { useClassroomConfigActions } from '../useClassroomConfigActions';

const mockUpdateMutate = vi.fn();
const mockSetActiveGroupMutate = vi.fn();

vi.mock('../../lib/trpc', () => ({
  trpc: {
    classrooms: {
      update: { mutate: (input: unknown): unknown => mockUpdateMutate(input) },
      setActiveGroup: { mutate: (input: unknown): unknown => mockSetActiveGroupMutate(input) },
    },
  },
}));

describe('useClassroomConfigActions', () => {
  const selectedClassroom: Classroom = {
    id: 'classroom-1',
    name: 'Aula 1',
    displayName: 'Aula 1',
    computerCount: 0,
    activeGroup: null,
    currentGroupId: 'group-default',
    defaultGroupId: 'group-default',
    status: 'operational',
    onlineMachineCount: 0,
  };

  const refetchClassrooms = vi.fn();

  beforeEach(() => {
    vi.clearAllMocks();
    refetchClassrooms.mockResolvedValue([
      {
        ...selectedClassroom,
        defaultGroupId: 'group-calendar',
      },
    ]);
  });

  afterEach(() => {
    localStorage.removeItem(PRODUCT_LOCALE_STORAGE_KEY);
  });

  it('updates active group and refreshes the classrooms', async () => {
    mockSetActiveGroupMutate.mockResolvedValue(undefined);
    refetchClassrooms.mockResolvedValue([
      {
        ...selectedClassroom,
        activeGroup: 'group-manual',
      },
    ]);

    const { result } = renderHook(() =>
      useClassroomConfigActions({
        selectedClassroom,
        refetchClassrooms,
      })
    );

    await act(async () => {
      await result.current.handleGroupChange('group-manual');
    });

    expect(mockSetActiveGroupMutate).toHaveBeenCalledWith({
      id: 'classroom-1',
      groupId: 'group-manual',
    });
    expect(refetchClassrooms).toHaveBeenCalledTimes(1);
  });

  it('maps the free browsing option to unrestricted with no group', async () => {
    mockSetActiveGroupMutate.mockResolvedValue(undefined);

    const { result } = renderHook(() =>
      useClassroomConfigActions({
        selectedClassroom,
        refetchClassrooms,
      })
    );

    await act(async () => {
      await result.current.handleGroupChange(CLASSROOM_UNRESTRICTED_SELECT_VALUE);
    });

    expect(mockSetActiveGroupMutate).toHaveBeenCalledWith({
      id: 'classroom-1',
      groupId: null,
      unrestricted: true,
    });
  });

  it('normalizes empty active group changes to null', async () => {
    mockSetActiveGroupMutate.mockResolvedValue(undefined);

    const { result } = renderHook(() =>
      useClassroomConfigActions({
        selectedClassroom,
        refetchClassrooms,
      })
    );

    await act(async () => {
      await result.current.handleGroupChange('');
    });

    expect(mockSetActiveGroupMutate).toHaveBeenCalledWith({
      id: 'classroom-1',
      groupId: null,
    });
  });

  it('refreshes the classrooms when the default group change succeeds', async () => {
    mockUpdateMutate.mockResolvedValue(undefined);

    const { result } = renderHook(() =>
      useClassroomConfigActions({
        selectedClassroom,
        refetchClassrooms,
      })
    );

    await act(async () => {
      await result.current.handleDefaultGroupChange('group-calendar');
    });

    expect(mockUpdateMutate).toHaveBeenCalledWith({
      id: 'classroom-1',
      defaultGroupId: 'group-calendar',
    });
    expect(refetchClassrooms).toHaveBeenCalledTimes(1);
  });

  it('sets actionable error when clearing default group fails with 400-like error', async () => {
    mockUpdateMutate.mockRejectedValue(new Error('BAD_REQUEST: default group required'));

    const { result } = renderHook(() =>
      useClassroomConfigActions({
        selectedClassroom,
        refetchClassrooms,
      })
    );

    await act(async () => {
      await result.current.handleDefaultGroupChange('');
    });

    expect(result.current.classroomConfigError).toBe(
      'Unable to update the default group. Try again.'
    );
  });

  it('sets fallback error when updating a non-empty default group fails', async () => {
    mockUpdateMutate.mockRejectedValue(new Error('FORBIDDEN'));

    const { result } = renderHook(() =>
      useClassroomConfigActions({
        selectedClassroom,
        refetchClassrooms,
      })
    );

    await act(async () => {
      await result.current.handleDefaultGroupChange('group-other');
    });

    expect(result.current.classroomConfigError).toBe(
      'Unable to update the default group. Try again.'
    );
  });

  it('updates captive portal domains through the classroom update model', async () => {
    mockUpdateMutate.mockResolvedValue(undefined);

    const { result } = renderHook(() =>
      useClassroomConfigActions({
        selectedClassroom,
        refetchClassrooms,
      })
    );

    await act(async () => {
      await result.current.handleCaptivePortalDomainsChange([' Login.EXAMPLE.test ']);
    });

    expect(mockUpdateMutate).toHaveBeenCalledWith({
      id: 'classroom-1',
      captivePortalDomains: [' Login.EXAMPLE.test '],
    });
  });

  it('sets actionable error when captive portal domain update fails', async () => {
    mockUpdateMutate.mockRejectedValue({ data: { code: 'BAD_REQUEST' } });

    const { result } = renderHook(() =>
      useClassroomConfigActions({
        selectedClassroom,
        refetchClassrooms,
      })
    );

    await act(async () => {
      await result.current.handleCaptivePortalDomainsChange(['https://portal.example.test']);
    });

    expect(result.current.classroomConfigError).toBe(
      'Enter exact domain names only, separated by commas.'
    );
  });

  it.each(['BAD_REQUEST', 'FORBIDDEN', 'UNAUTHORIZED', 'INTERNAL_SERVER_ERROR'])(
    'shows the Spanish default group error for %s',
    async (code) => {
      localStorage.setItem(PRODUCT_LOCALE_STORAGE_KEY, 'es');
      mockUpdateMutate.mockRejectedValueOnce({ data: { code } });

      const { result } = renderHook(() =>
        useClassroomConfigActions({
          selectedClassroom,
          refetchClassrooms,
        })
      );

      await act(async () => {
        await result.current.handleDefaultGroupChange('group-calendar');
      });

      expect(result.current.classroomConfigError).toBe(
        'No se pudo actualizar el grupo por defecto. Inténtalo de nuevo.'
      );
    }
  );

  it.each([
    ['BAD_REQUEST', 'Escribe solo nombres de dominio exactos, separados por comas.'],
    [
      'INTERNAL_SERVER_ERROR',
      'No se pudieron actualizar los dominios del portal cautivo. Inténtalo de nuevo.',
    ],
  ])('shows the Spanish captive portal error for %s', async (code, expectedMessage) => {
    localStorage.setItem(PRODUCT_LOCALE_STORAGE_KEY, 'es');
    mockUpdateMutate.mockRejectedValueOnce({ data: { code } });

    const { result } = renderHook(() =>
      useClassroomConfigActions({
        selectedClassroom,
        refetchClassrooms,
      })
    );

    await act(async () => {
      await result.current.handleCaptivePortalDomainsChange(['portal.example.test']);
    });

    expect(result.current.classroomConfigError).toBe(expectedMessage);
  });

  it('ignores config changes when no classroom is selected', async () => {
    const { result } = renderHook(() =>
      useClassroomConfigActions({
        selectedClassroom: null,
        refetchClassrooms,
      })
    );

    await act(async () => {
      await result.current.handleGroupChange('group-manual');
      await result.current.handleDefaultGroupChange('group-manual');
      await result.current.handleCaptivePortalDomainsChange(['portal.example.test']);
    });

    expect(mockSetActiveGroupMutate).not.toHaveBeenCalled();
    expect(mockUpdateMutate).not.toHaveBeenCalled();
  });
});
