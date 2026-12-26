import { act, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { useClassroomsViewModel } from '../useClassroomsViewModel';
import { renderHookWithQueryClient } from '../../test-utils/query';

const {
  mockIsAdmin,
  mockListClassrooms,
  mockCreateClassroom,
  mockDeleteClassroom,
  mockRequestClassroomMachinesDecommission,
  mockForgetClassroomMachines,
  mockRefetchGroups,
  mockUseAllowedGroups,
  mockListFavorites,
  mockSetFavorite,
} = vi.hoisted(() => ({
  mockListFavorites: vi.fn(),
  mockSetFavorite: vi.fn(),
  mockIsAdmin: vi.fn(),
  mockListClassrooms: vi.fn(),
  mockCreateClassroom: vi.fn(),
  mockDeleteClassroom: vi.fn(),
  mockRequestClassroomMachinesDecommission: vi.fn(),
  mockForgetClassroomMachines: vi.fn(),
  mockRefetchGroups: vi.fn(),
  mockUseAllowedGroups: vi.fn(),
}));

vi.mock('../../lib/auth', () => ({
  isAdmin: (): unknown => mockIsAdmin(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    classrooms: {
      list: { query: (): unknown => mockListClassrooms() },
      create: { mutate: (input: unknown): unknown => mockCreateClassroom(input) },
      delete: { mutate: (input: unknown): unknown => mockDeleteClassroom(input) },
      requestClassroomMachinesDecommission: {
        mutate: (input: unknown): unknown => mockRequestClassroomMachinesDecommission(input),
      },
      forgetClassroomMachines: {
        mutate: (input: unknown): unknown => mockForgetClassroomMachines(input),
      },
      listFavorites: { query: (): unknown => mockListFavorites() },
      setFavorite: { mutate: (input: unknown): unknown => mockSetFavorite(input) },
    },
  },
}));

vi.mock('../useAllowedGroups', () => ({
  useAllowedGroups: (): unknown => mockUseAllowedGroups(),
}));

let queryClient: ReturnType<typeof renderHookWithQueryClient>['queryClient'] | null = null;

function renderUseClassroomsViewModel(initialSelectedClassroomId?: string | null) {
  const rendered = renderHookWithQueryClient(() =>
    useClassroomsViewModel({ initialSelectedClassroomId })
  );
  queryClient = rendered.queryClient;
  return rendered;
}

describe('useClassroomsViewModel', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockIsAdmin.mockReturnValue(true);
    mockListFavorites.mockResolvedValue({ classroomIds: [] });
    mockCreateClassroom.mockResolvedValue({ id: 'classroom-2' });
    mockDeleteClassroom.mockResolvedValue(undefined);
    mockRequestClassroomMachinesDecommission.mockResolvedValue({ requested: 2, skipped: 0 });
    mockForgetClassroomMachines.mockResolvedValue({ removed: 2 });
    mockRefetchGroups.mockResolvedValue(undefined);
    mockUseAllowedGroups.mockReturnValue({
      groups: [{ id: 'group-1', name: 'grupo-1', displayName: 'Grupo 1' }],
      groupById: new Map([['group-1', { id: 'group-1', name: 'grupo-1', displayName: 'Grupo 1' }]]),
      options: [{ value: 'group-1', label: 'Grupo 1' }],
      isLoading: false,
      error: null,
      refetch: mockRefetchGroups,
    });
  });

  afterEach(() => {
    queryClient?.clear();
    queryClient = null;
  });

  it('loads classrooms, derives display state, and clears selection when the filter empties the list', async () => {
    mockListClassrooms.mockResolvedValueOnce([
      {
        id: 'classroom-1',
        name: 'Laboratorio Norte',
        displayName: 'Laboratorio Norte',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        currentGroupSource: 'none',
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
        machines: [],
      },
      {
        id: 'classroom-2',
        name: 'South Classroom',
        displayName: 'South Classroom',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        currentGroupSource: 'none',
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
        machines: [],
      },
    ]);

    const firstRender = renderUseClassroomsViewModel();
    const { result } = firstRender;

    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });

    expect(result.current.filteredClassrooms).toHaveLength(2);
    expect(result.current.selectedClassroomId).toBe('classroom-1');
    expect(result.current.calendarGroupsForDisplay).toEqual([
      { id: 'group-1', displayName: 'grupo-1' },
    ]);

    act(() => {
      result.current.setSearchQuery('  south classroom  ');
    });

    await waitFor(() => {
      expect(result.current.filteredClassrooms).toHaveLength(1);
      expect(result.current.filteredClassrooms[0].id).toBe('classroom-2');
      expect(result.current.selectedClassroomId).toBe('classroom-2');
    });

    act(() => {
      result.current.setSearchQuery('sin coincidencias');
    });

    await waitFor(() => {
      expect(result.current.filteredClassrooms).toEqual([]);
      expect(result.current.selectedClassroom).toBeNull();
      expect(result.current.selectedClassroomId).toBeNull();
    });
  });

  it('selects the requested classroom first when a classroom id is provided', async () => {
    mockListClassrooms.mockResolvedValueOnce([
      {
        id: 'classroom-1',
        name: 'Laboratorio Norte',
        displayName: 'Laboratorio Norte',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        currentGroupSource: 'none',
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
        machines: [],
      },
      {
        id: 'classroom-2',
        name: 'South Classroom',
        displayName: 'South Classroom',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        currentGroupSource: 'none',
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
        machines: [],
      },
    ]);

    const { result } = renderUseClassroomsViewModel('classroom-2');

    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });

    expect(result.current.selectedClassroomId).toBe('classroom-2');
    expect(result.current.selectedClassroom?.id).toBe('classroom-2');
  });

  it('applies a changed initial classroom selection and clears an active search filter', async () => {
    const room = (id: string, name: string) => ({
      id,
      name,
      displayName: name,
      defaultGroupId: null,
      activeGroupId: null,
      currentGroupId: null,
      currentGroupSource: 'none',
      status: 'operational',
      machineCount: 0,
      onlineMachineCount: 0,
      machines: [],
    });
    mockListClassrooms.mockResolvedValue([
      room('classroom-1', 'Laboratorio Norte'),
      room('classroom-2', 'South Classroom'),
    ]);

    let initialSelectedClassroomId: string | null = null;
    const rendered = renderHookWithQueryClient(() =>
      useClassroomsViewModel({ initialSelectedClassroomId })
    );
    queryClient = rendered.queryClient;
    const { result, rerender } = rendered;

    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
      expect(result.current.selectedClassroomId).toBe('classroom-1');
    });

    act(() => {
      result.current.setSearchQuery('laboratorio norte');
    });

    await waitFor(() => {
      expect(result.current.filteredClassrooms.map((c) => c.id)).toEqual(['classroom-1']);
    });

    initialSelectedClassroomId = 'classroom-2';
    rerender();

    await waitFor(() => {
      expect(result.current.searchQuery).toBe('');
      expect(result.current.filteredClassrooms).toHaveLength(2);
      expect(result.current.selectedClassroomId).toBe('classroom-2');
      expect(result.current.selectedClassroom?.id).toBe('classroom-2');
    });
  });

  it('creates a classroom, refreshes the list, and selects the created row', async () => {
    mockListClassrooms
      .mockResolvedValueOnce([
        {
          id: 'classroom-1',
          name: 'Aula 1',
          displayName: 'Aula 1',
          defaultGroupId: null,
          activeGroupId: null,
          currentGroupId: null,
          currentGroupSource: 'none',
          status: 'operational',
          machineCount: 0,
          onlineMachineCount: 0,
          machines: [],
        },
      ])
      .mockResolvedValueOnce([
        {
          id: 'classroom-1',
          name: 'Aula 1',
          displayName: 'Aula 1',
          defaultGroupId: null,
          activeGroupId: null,
          currentGroupId: null,
          currentGroupSource: 'none',
          status: 'operational',
          machineCount: 0,
          onlineMachineCount: 0,
          machines: [],
        },
        {
          id: 'classroom-2',
          name: 'Aula 2',
          displayName: 'Aula 2',
          defaultGroupId: 'group-1',
          activeGroupId: null,
          currentGroupId: 'group-1',
          currentGroupSource: 'default',
          status: 'operational',
          machineCount: 0,
          onlineMachineCount: 0,
          machines: [],
        },
      ]);

    const { result } = renderUseClassroomsViewModel();

    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });

    act(() => {
      result.current.newModal.open();
      result.current.newModal.setName('Aula 2');
      result.current.newModal.setGroup('group-1');
    });

    await act(async () => {
      await result.current.newModal.create();
    });

    expect(mockCreateClassroom).toHaveBeenCalledWith({
      name: 'Aula 2',
      defaultGroupId: 'group-1',
    });

    await waitFor(() => {
      expect(result.current.selectedClassroomId).toBe('classroom-2');
      expect(result.current.newModal.isOpen).toBe(false);
      expect(result.current.newModal.newName).toBe('');
    });
  });

  it('lists favorite classrooms first, selects one initially and toggles favorites', async () => {
    const room = (id: string, name: string) => ({
      id,
      name,
      displayName: name,
      defaultGroupId: null,
      activeGroupId: null,
      currentGroupId: null,
      currentGroupSource: 'none',
      status: 'operational',
      machineCount: 0,
      onlineMachineCount: 0,
      machines: [],
    });
    mockListClassrooms.mockResolvedValue([
      room('classroom-1', 'Aula 1'),
      room('classroom-2', 'Aula 2'),
      room('classroom-3', 'Aula 3'),
    ]);
    mockListFavorites.mockResolvedValue({ classroomIds: ['classroom-3'] });
    mockSetFavorite.mockResolvedValue({ classroomIds: ['classroom-3', 'classroom-2'] });

    const { result } = renderUseClassroomsViewModel();

    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });

    expect(result.current.filteredClassrooms.map((c) => c.id)).toEqual([
      'classroom-3',
      'classroom-1',
      'classroom-2',
    ]);
    expect(result.current.selectedClassroomId).toBe('classroom-3');
    expect(result.current.isFavoriteClassroom('classroom-3')).toBe(true);

    act(() => {
      result.current.toggleFavoriteClassroom('classroom-2');
    });

    await waitFor(() => {
      expect(result.current.filteredClassrooms.map((c) => c.id)).toEqual([
        'classroom-2',
        'classroom-3',
        'classroom-1',
      ]);
    });
    expect(mockSetFavorite).toHaveBeenCalledWith({ classroomId: 'classroom-2', favorite: true });
    expect(result.current.selectedClassroomId).toBe('classroom-3');
  });

  it('keeps listing classrooms when favorites cannot be loaded', async () => {
    mockListClassrooms.mockResolvedValue([]);
    mockListFavorites.mockRejectedValue(new Error('No such procedure'));

    const { result } = renderUseClassroomsViewModel();

    await waitFor(
      () => {
        expect(result.current.isInitialLoading).toBe(false);
      },
      { timeout: 5000 }
    );
    expect(result.current.loadError).toBeNull();
    expect(result.current.isFavoriteClassroom('anything')).toBe(false);
  });

  it('validates blank classroom names before calling the API', async () => {
    mockListClassrooms.mockResolvedValueOnce([]);

    const { result } = renderUseClassroomsViewModel();

    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });

    act(() => {
      result.current.newModal.open();
      result.current.newModal.setName('   ');
    });

    await act(async () => {
      await result.current.newModal.create();
    });

    expect(mockCreateClassroom).not.toHaveBeenCalled();
    expect(result.current.newModal.newError).toBe('Classroom name is required');
  });

  it('deletes the selected classroom and exposes retry helpers after load failures', async () => {
    mockListClassrooms
      .mockRejectedValueOnce(new Error('boom'))
      .mockResolvedValueOnce([
        {
          id: 'classroom-1',
          name: 'Aula 1',
          displayName: 'Aula 1',
          defaultGroupId: null,
          activeGroupId: null,
          currentGroupId: null,
          currentGroupSource: 'none',
          status: 'operational',
          machineCount: 0,
          onlineMachineCount: 0,
          machines: [],
        },
        {
          id: 'classroom-2',
          name: 'Aula 2',
          displayName: 'Aula 2',
          defaultGroupId: null,
          activeGroupId: null,
          currentGroupId: null,
          currentGroupSource: 'none',
          status: 'operational',
          machineCount: 0,
          onlineMachineCount: 0,
          machines: [],
        },
      ])
      .mockResolvedValueOnce([
        {
          id: 'classroom-2',
          name: 'Aula 2',
          displayName: 'Aula 2',
          defaultGroupId: null,
          activeGroupId: null,
          currentGroupId: null,
          currentGroupSource: 'none',
          status: 'operational',
          machineCount: 0,
          onlineMachineCount: 0,
          machines: [],
        },
      ]);

    const { result } = renderUseClassroomsViewModel();

    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
      expect(result.current.loadError).toBe('Unable to load classrooms');
    });

    act(() => {
      result.current.retryLoad();
    });

    await waitFor(() => {
      expect(result.current.filteredClassrooms).toHaveLength(2);
      expect(mockRefetchGroups).toHaveBeenCalledTimes(1);
    });

    act(() => {
      result.current.deleteDialog.open();
    });

    await act(async () => {
      await result.current.deleteDialog.confirm();
    });

    expect(mockDeleteClassroom).toHaveBeenCalledWith({ id: 'classroom-1' });

    await waitFor(() => {
      expect(result.current.selectedClassroomId).toBe('classroom-2');
      expect(result.current.deleteDialog.isOpen).toBe(false);
    });
  });

  it('keeps the delete dialog open and refreshes when a machine enrollment wins the race', async () => {
    const room = (machineCount: number) => ({
      id: 'classroom-1',
      name: 'Aula 1',
      displayName: 'Aula 1',
      defaultGroupId: null,
      activeGroupId: null,
      currentGroupId: null,
      currentGroupSource: 'none',
      status: 'operational',
      machineCount,
      onlineMachineCount: 0,
      machines: [],
    });
    mockListClassrooms.mockResolvedValueOnce([room(0)]).mockResolvedValueOnce([room(1)]);
    mockDeleteClassroom.mockRejectedValueOnce(new Error('CONFLICT'));

    const { result } = renderUseClassroomsViewModel();
    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });

    act(() => {
      result.current.deleteDialog.open();
    });
    await act(async () => {
      await result.current.deleteDialog.confirm();
    });

    expect(mockDeleteClassroom).toHaveBeenCalledWith({ id: 'classroom-1' });
    await waitFor(() => {
      expect(result.current.deleteDialog.isOpen).toBe(true);
      expect(result.current.selectedClassroom?.computerCount).toBe(1);
      expect(result.current.deleteDialog.error).toBe('Could not delete the classroom. Try again.');
    });
  });

  it('bulk-decommissions every machine of the classroom and closes the dialog', async () => {
    mockListClassrooms.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Aula 1',
        displayName: 'Aula 1',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        currentGroupSource: 'none',
        status: 'operational',
        machineCount: 2,
        onlineMachineCount: 0,
        machines: [],
      },
    ]);

    const { result } = renderUseClassroomsViewModel();
    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });
    act(() => {
      result.current.deleteDialog.open();
    });

    await act(async () => {
      await result.current.deleteDialog.decommissionAll();
    });

    expect(mockRequestClassroomMachinesDecommission).toHaveBeenCalledWith({
      classroomId: 'classroom-1',
    });
    await waitFor(() => {
      expect(result.current.deleteDialog.isOpen).toBe(false);
    });
  });

  it('bulk-forgets every machine of the classroom and reports failures in the dialog', async () => {
    mockListClassrooms.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Aula 1',
        displayName: 'Aula 1',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        currentGroupSource: 'none',
        status: 'operational',
        machineCount: 2,
        onlineMachineCount: 0,
        machines: [],
      },
    ]);
    mockForgetClassroomMachines.mockRejectedValueOnce(new Error('boom'));

    const { result } = renderUseClassroomsViewModel();
    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });
    act(() => {
      result.current.deleteDialog.open();
    });

    await act(async () => {
      await result.current.deleteDialog.forgetAll();
    });

    expect(mockForgetClassroomMachines).toHaveBeenCalledWith({ classroomId: 'classroom-1' });
    expect(result.current.deleteDialog.isOpen).toBe(true);
    expect(result.current.deleteDialog.error).toBe('Could not remove the computers. Try again.');
  });

  const plainRoom = (id: string, name: string) => ({
    id,
    name,
    displayName: name,
    defaultGroupId: null,
    activeGroupId: null,
    currentGroupId: null,
    currentGroupSource: 'none',
    status: 'operational',
    machineCount: 0,
    onlineMachineCount: 0,
    machines: [],
  });

  it('returns the created classroom and shows it even if the search hid it', async () => {
    mockListClassrooms
      .mockResolvedValueOnce([plainRoom('classroom-1', 'Aula 1')])
      .mockResolvedValue([plainRoom('classroom-1', 'Aula 1'), plainRoom('classroom-2', 'Taller')]);
    const { result } = renderUseClassroomsViewModel();
    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });
    act(() => {
      result.current.setSearchQuery('aula');
      result.current.newModal.setName('Taller');
    });

    let createdId: string | null = null;
    await act(async () => {
      createdId = await result.current.newModal.create();
    });

    expect(createdId).toBe('classroom-2');
    await waitFor(() => {
      expect(result.current.searchQuery).toBe('');
      expect(result.current.selectedClassroom?.id).toBe('classroom-2');
    });
  });

  it('returns no classroom when creating fails', async () => {
    mockListClassrooms.mockResolvedValue([plainRoom('classroom-1', 'Aula 1')]);
    mockCreateClassroom.mockRejectedValue(new Error('nope'));
    const { result } = renderUseClassroomsViewModel();
    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });
    act(() => {
      result.current.newModal.setName('Taller');
    });

    let createdId: string | null = 'unset';
    await act(async () => {
      createdId = await result.current.newModal.create();
    });

    expect(createdId).toBeNull();
  });

  it('keeps a search filter that already shows the requested classroom', async () => {
    mockListClassrooms.mockResolvedValue([
      plainRoom('classroom-1', 'Aula 1'),
      plainRoom('classroom-2', 'Aula 2'),
    ]);
    let initialSelectedClassroomId: string | null = null;
    const rendered = renderHookWithQueryClient(() =>
      useClassroomsViewModel({ initialSelectedClassroomId })
    );
    queryClient = rendered.queryClient;
    const { result, rerender } = rendered;
    await waitFor(() => {
      expect(result.current.isInitialLoading).toBe(false);
    });
    act(() => {
      result.current.setSearchQuery('aula');
    });

    initialSelectedClassroomId = 'classroom-2';
    rerender();

    await waitFor(() => {
      expect(result.current.selectedClassroomId).toBe('classroom-2');
    });
    expect(result.current.searchQuery).toBe('aula');
  });

  it('offers the whole list to check ids only once it can be trusted', async () => {
    let resolveList: (value: unknown) => void = () => undefined;
    mockListClassrooms.mockReturnValueOnce(
      new Promise((resolve) => {
        resolveList = resolve;
      })
    );
    const { result } = renderUseClassroomsViewModel();
    expect(result.current.loadedClassrooms).toBeNull();

    await act(async () => {
      resolveList([plainRoom('classroom-1', 'Aula 1'), plainRoom('classroom-2', 'Taller')]);
      await Promise.resolve();
    });
    act(() => {
      result.current.setSearchQuery('aula');
    });

    await waitFor(() => {
      expect(result.current.filteredClassrooms).toHaveLength(1);
      expect(result.current.loadedClassrooms?.map((room) => room.id)).toEqual([
        'classroom-1',
        'classroom-2',
      ]);
    });
  });

  it('offers no list to check ids after a failed load', async () => {
    mockListClassrooms.mockRejectedValue(new Error('down'));
    const { result } = renderUseClassroomsViewModel();

    await waitFor(() => {
      expect(result.current.loadError).not.toBeNull();
    });
    expect(result.current.loadedClassrooms).toBeNull();
  });
});
