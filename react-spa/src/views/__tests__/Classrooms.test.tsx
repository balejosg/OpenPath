import { Profiler, useState } from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { act, screen, waitFor, fireEvent, within } from '@testing-library/react';
import Classrooms from '../Classrooms';
import type { ClassroomDetailTabRequest } from '../../components/classrooms/ClassroomDetailPane';
import { USER_KEY } from '../../lib/auth-storage';
import { trpc } from '../../lib/trpc';
import { renderWithQueryClient } from '../../test-utils/query';

const hookOverrides = vi.hoisted(() => ({
  useClassroomsViewModel: null as null | ((...args: unknown[]) => unknown),
  useClassroomGroupControls: null as null | ((...args: unknown[]) => unknown),
  useClassroomSchedules: null as null | ((...args: unknown[]) => unknown),
  useClassroomMachines: null as null | ((...args: unknown[]) => unknown),
}));

let queryClient: ReturnType<typeof renderWithQueryClient>['queryClient'] | null = null;

function renderClassrooms(props?: React.ComponentProps<typeof Classrooms>) {
  const rendered = renderWithQueryClient(<Classrooms {...props} />);
  queryClient = rendered.queryClient;
  return rendered;
}

afterEach(() => {
  localStorage.clear();
  queryClient?.clear();
  queryClient = null;
  hookOverrides.useClassroomsViewModel = null;
  hookOverrides.useClassroomGroupControls = null;
  hookOverrides.useClassroomSchedules = null;
  hookOverrides.useClassroomMachines = null;
});

const mockClassroomsListQuery = vi.fn();
const mockClassroomsUpdateMutate = vi.fn();
const mockGroupsListQuery = vi.fn();
const mockSchedulesByClassroomQuery = vi.fn();
const mockExemptionsListQuery = vi.fn();
const mockListApprovedAppsQuery = vi.fn();
const mockListAppRequestsQuery = vi.fn();
const mockGetVmInternetQuery = vi.fn();
const mockUsersListQuery = vi.fn((): Promise<unknown[]> => Promise.resolve([]));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    classrooms: {
      list: { query: (): unknown => mockClassroomsListQuery() },
      create: { mutate: vi.fn() },
      update: { mutate: (input: unknown): unknown => mockClassroomsUpdateMutate(input) },
      delete: { mutate: vi.fn() },
      setActiveGroup: { mutate: vi.fn() },
      listExemptions: { query: (): unknown => mockExemptionsListQuery() },
      listFavorites: { query: (): unknown => Promise.resolve({ classroomIds: [] }) },
      setFavorite: { mutate: vi.fn() },
      createExemption: { mutate: vi.fn() },
      deleteExemption: { mutate: vi.fn() },
      listApprovedApps: { query: (): unknown => mockListApprovedAppsQuery() },
      listAppRequests: { query: (): unknown => mockListAppRequestsQuery() },
      getVmInternet: { query: (): unknown => mockGetVmInternetQuery() },
    },
    users: {
      list: { query: (): unknown => mockUsersListQuery() },
    },
    groups: {
      list: { query: (): unknown => mockGroupsListQuery() },
    },
    schedules: {
      getByClassroom: { query: (): unknown => mockSchedulesByClassroomQuery() },
      create: { mutate: vi.fn() },
      update: { mutate: vi.fn() },
      createOneOff: { mutate: vi.fn() },
      updateOneOff: { mutate: vi.fn() },
      delete: { mutate: vi.fn() },
    },
  },
}));

vi.mock('../../components/WeeklyCalendar', () => ({
  default: () => <div data-testid="weekly-calendar" />,
}));

vi.mock('../../components/ScheduleFormModal', () => ({
  default: ({ onSave, onClose }: { onSave: (value: unknown) => void; onClose: () => void }) => (
    <div data-testid="schedule-form-modal">
      <button onClick={() => onSave({ groupId: 'group-default' })}>Save schedule</button>
      <button onClick={onClose}>Close weekly schedule</button>
    </div>
  ),
}));

vi.mock('../../components/OneOffScheduleFormModal', () => ({
  default: ({ onSave, onClose }: { onSave: (value: unknown) => void; onClose: () => void }) => (
    <div data-testid="one-off-schedule-form-modal">
      <button onClick={() => onSave({ groupId: 'group-next' })}>Save one-off schedule</button>
      <button onClick={onClose}>Close one-off schedule</button>
    </div>
  ),
}));

vi.mock('../../hooks/useClassroomsViewModel', async () => {
  const actual = await vi.importActual<typeof import('../../hooks/useClassroomsViewModel')>(
    '../../hooks/useClassroomsViewModel'
  );
  const actualHook = actual.useClassroomsViewModel as (...args: unknown[]) => unknown;

  return {
    ...actual,
    useClassroomsViewModel: (...args: unknown[]) =>
      hookOverrides.useClassroomsViewModel
        ? hookOverrides.useClassroomsViewModel(...args)
        : actualHook(...args),
  };
});

vi.mock('../../hooks/useClassroomGroupControls', async () => {
  const actual = await vi.importActual<typeof import('../../hooks/useClassroomGroupControls')>(
    '../../hooks/useClassroomGroupControls'
  );
  const actualHook = actual.useClassroomGroupControls as (...args: unknown[]) => unknown;

  return {
    ...actual,
    useClassroomGroupControls: (...args: unknown[]) =>
      hookOverrides.useClassroomGroupControls
        ? hookOverrides.useClassroomGroupControls(...args)
        : actualHook(...args),
  };
});

vi.mock('../../hooks/useClassroomSchedules', async () => {
  const actual = await vi.importActual<typeof import('../../hooks/useClassroomSchedules')>(
    '../../hooks/useClassroomSchedules'
  );
  const actualHook = actual.useClassroomSchedules as (...args: unknown[]) => unknown;

  return {
    ...actual,
    useClassroomSchedules: (...args: unknown[]) =>
      hookOverrides.useClassroomSchedules
        ? hookOverrides.useClassroomSchedules(...args)
        : actualHook(...args),
  };
});

vi.mock('../../hooks/useClassroomMachines', async () => {
  const actual = await vi.importActual<typeof import('../../hooks/useClassroomMachines')>(
    '../../hooks/useClassroomMachines'
  );
  const actualHook = actual.useClassroomMachines as (...args: unknown[]) => unknown;

  return {
    ...actual,
    useClassroomMachines: (...args: unknown[]) =>
      hookOverrides.useClassroomMachines
        ? hookOverrides.useClassroomMachines(...args)
        : actualHook(...args),
  };
});

function buildClassroom(overrides: Record<string, unknown> = {}) {
  return {
    id: 'classroom-1',
    name: 'Laboratorio Norte',
    displayName: 'Laboratorio Norte',
    defaultGroupId: 'group-default',
    defaultGroupDisplayName: 'Grupo Default',
    activeGroupId: null,
    currentGroupId: 'group-default',
    currentGroupDisplayName: 'Grupo Default',
    currentGroupSource: 'default',
    status: 'operational',
    machineCount: 0,
    onlineMachineCount: 0,
    computerCount: 0,
    ...overrides,
  } as const;
}

function installHookOverrides(options?: {
  isInitialLoading?: boolean;
  loadError?: string | null;
  admin?: boolean;
  selectedClassroom?: Record<string, unknown>;
  newModalOpen?: boolean;
  activeGroupOverwriteOpen?: boolean;
  scheduleFormOpen?: boolean;
  oneOffFormOpen?: boolean;
  deleteDialogOpen?: boolean;
  scheduleDeleteOpen?: boolean;
  enrollPlatform?: 'linux' | 'windows';
  enrollCopied?: boolean;
}) {
  const selectedClassroom = buildClassroom(options?.selectedClassroom);
  const retryLoad = vi.fn();
  const setSelectedClassroomId = vi.fn();
  const setSearchQuery = vi.fn();
  const refetchClassrooms = vi.fn().mockResolvedValue(undefined);
  const closeNewModal = vi.fn();
  const createNewModal = vi.fn();
  const setNewModalName = vi.fn();
  const setNewModalGroup = vi.fn();
  const closeDeleteDialog = vi.fn();
  const confirmDeleteDialog = vi.fn();
  const closeOverwriteConfirm = vi.fn();
  const confirmOverwrite = vi.fn();
  const closeScheduleForm = vi.fn();
  const closeOneOffForm = vi.fn();
  const closeScheduleDelete = vi.fn();
  const confirmScheduleDelete = vi.fn();
  const closeEnrollModal = vi.fn();
  const selectPlatform = vi.fn();
  const copyEnrollCommand = vi.fn();

  hookOverrides.useClassroomsViewModel = () => ({
    admin: options?.admin ?? true,
    allowedGroups: [
      { id: 'group-default', name: 'default', displayName: 'Grupo Default' },
      { id: 'group-next', name: 'next', displayName: 'Grupo Next' },
    ],
    calendarGroupsForDisplay: [],
    deleteDialog: {
      isOpen: options?.deleteDialogOpen ?? false,
      deleting: false,
      bulkAction: null,
      error: null,
      open: vi.fn(),
      close: closeDeleteDialog,
      confirm: confirmDeleteDialog,
      decommissionAll: vi.fn(),
      forgetAll: vi.fn(),
    },
    loadedClassrooms: [{ id: 'classroom-1' }, { id: 'classroom-2' }],
    filteredClassrooms:
      options?.isInitialLoading || options?.loadError
        ? []
        : [
            selectedClassroom,
            buildClassroom({
              id: 'classroom-2',
              name: 'South Classroom',
              displayName: 'South Classroom',
            }),
          ],
    isFavoriteClassroom: () => false,
    toggleFavoriteClassroom: vi.fn(),
    groupById: new Map([
      ['group-default', { id: 'group-default', name: 'default', displayName: 'Grupo Default' }],
      ['group-next', { id: 'group-next', name: 'next', displayName: 'Grupo Next' }],
    ]),
    groupOptions: [
      { value: 'group-default', label: 'Grupo Default' },
      { value: 'group-next', label: 'Grupo Next' },
    ],
    isInitialLoading: options?.isInitialLoading ?? false,
    loadError: options?.loadError ?? null,
    newModal: {
      isOpen: options?.newModalOpen ?? false,
      saving: false,
      newName: 'Laboratorio C',
      newGroup: 'group-default',
      newError: 'Name is required',
      open: vi.fn(),
      close: closeNewModal,
      setName: setNewModalName,
      setGroup: setNewModalGroup,
      create: createNewModal,
    },
    refetchClassrooms,
    retryLoad,
    searchQuery: '',
    selectedClassroom,
    selectedClassroomId: selectedClassroom.id,
    setSearchQuery,
    setSelectedClassroomId,
  });

  hookOverrides.useClassroomGroupControls = () => ({
    activeGroupOverwriteConfirm:
      (options?.activeGroupOverwriteOpen ?? false)
        ? { currentGroupId: 'group-default', nextGroupId: 'group-next' }
        : null,
    activeGroupOverwriteLoading: false,
    activeGroupSelectValue: '',
    classroomConfigError: '',
    closeActiveGroupOverwriteConfirm: closeOverwriteConfirm,
    confirmActiveGroupOverwrite: confirmOverwrite,
    defaultGroupSelectValue: 'group-default',
    handleDefaultGroupChange: vi.fn(),
    requestActiveGroupChange: vi.fn(),
    resolveGroupName: (groupId: string | null) =>
      groupId === 'group-next' ? 'Grupo Next' : 'Grupo Default',
    selectedClassroomSource: 'default',
  });

  hookOverrides.useClassroomSchedules = (...args: unknown[]) => {
    const [params] = args as [{ onSchedulesUpdated?: () => Promise<void> }];
    void params.onSchedulesUpdated?.();

    return {
      schedules: [],
      oneOffSchedules: [],
      loadingSchedules: false,
      scheduleFormOpen: options?.scheduleFormOpen ?? false,
      editingSchedule: null,
      scheduleFormDay: 1,
      scheduleFormStartTime: '09:00',
      oneOffFormOpen: options?.oneOffFormOpen ?? false,
      editingOneOffSchedule: null,
      scheduleSaving: false,
      scheduleError: '',
      scheduleDeleteTarget:
        (options?.scheduleDeleteOpen ?? false) ? { label: 'Monday 09:00-10:00' } : null,
      openScheduleCreate: vi.fn(),
      openScheduleEdit: vi.fn(),
      closeScheduleForm,
      openOneOffScheduleCreate: vi.fn(),
      openOneOffScheduleEdit: vi.fn(),
      closeOneOffScheduleForm: closeOneOffForm,
      handleScheduleSave: vi.fn(),
      handleOneOffScheduleSave: vi.fn(),
      requestScheduleDelete: vi.fn(),
      requestOneOffScheduleDelete: vi.fn(),
      closeScheduleDelete,
      handleConfirmDeleteSchedule: confirmScheduleDelete,
    };
  };

  hookOverrides.useClassroomMachines = () => ({
    activeSchedule: null,
    exemptionByMachineId: new Map(),
    exemptionMutating: {},
    exemptionsError: null,
    handleCreateExemption: vi.fn(),
    handleDeleteExemption: vi.fn(),
    loadingExemptions: false,
    sortedOneOffSchedules: [],
    enrollModal: {
      isOpen: true,
      enrollToken: 'classroom-enroll-token',
      loadingToken: false,
      enrollPlatform: options?.enrollPlatform ?? 'linux',
      enrollCommand:
        options?.enrollPlatform === 'windows'
          ? 'powershell -File install-agent.ps1'
          : 'curl -fsSL https://example.com/install.sh | bash',
      close: closeEnrollModal,
      open: vi.fn(),
      selectPlatform,
      copy: copyEnrollCommand,
      isCopied: options?.enrollCopied ?? false,
    },
  });

  return {
    retryLoad,
    refetchClassrooms,
    setSelectedClassroomId,
    setNewModalName,
    setNewModalGroup,
    createNewModal,
    closeNewModal,
    closeDeleteDialog,
    confirmDeleteDialog,
    closeOverwriteConfirm,
    confirmOverwrite,
    closeScheduleForm,
    closeOneOffForm,
    closeScheduleDelete,
    confirmScheduleDelete,
    closeEnrollModal,
    selectPlatform,
    copyEnrollCommand,
  };
}

describe('Classrooms', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockClassroomsUpdateMutate.mockResolvedValue(undefined);

    mockGroupsListQuery.mockResolvedValue([
      { id: 'group-default', name: 'default', displayName: 'Grupo Default' },
      { id: 'group-calendar', name: 'calendar', displayName: 'Grupo Horario' },
    ]);

    mockSchedulesByClassroomQuery.mockResolvedValue({ schedules: [], oneOffSchedules: [] });
    mockExemptionsListQuery.mockResolvedValue({ exemptions: [] });
    // Unless a test says otherwise, the Applications cards stay loading: no late renders.
    const pendingForever = () => new Promise(() => undefined);
    mockListApprovedAppsQuery.mockImplementation(pendingForever);
    mockListAppRequestsQuery.mockImplementation(pendingForever);
    mockGetVmInternetQuery.mockImplementation(pendingForever);
  });

  it('offers exclusive access in the settings to administrators', async () => {
    installHookOverrides({ admin: true });

    renderClassrooms();

    expect(await screen.findByTestId('classroom-exclusive-access-card')).toBeInTheDocument();
    await waitFor(() => expect(mockUsersListQuery).toHaveBeenCalled());
  });

  it('hides exclusive access from teachers and never asks for the user list', () => {
    mockUsersListQuery.mockClear();
    installHookOverrides({ admin: false });

    renderClassrooms();

    expect(screen.queryByTestId('classroom-exclusive-access-card')).not.toBeInTheDocument();
    expect(mockUsersListQuery).not.toHaveBeenCalled();
  });

  it('renders the Windows action for the currently selected classroom', async () => {
    const renderWindowsInstallAction = vi.fn((classroomId: string) => (
      <a href={`/installer/${classroomId}.exe`}>Installer {classroomId}</a>
    ));
    installHookOverrides({ enrollPlatform: 'windows' });

    renderClassrooms({ renderWindowsInstallAction });

    const action = await screen.findByRole('link', { name: 'Installer classroom-1' });
    expect(action).toBeInTheDocument();
    expect(renderWindowsInstallAction).toHaveBeenCalledWith('classroom-1');
    expect(action.compareDocumentPosition(screen.getByText('PowerShell alternative'))).toBe(
      Node.DOCUMENT_POSITION_FOLLOWING
    );
  });

  it('shows current group as default when it matches default group', async () => {
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Aula 1',
        displayName: 'Aula 1',
        defaultGroupId: 'group-default',
        activeGroupId: null,
        currentGroupId: 'group-default',
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);

    renderClassrooms();

    await waitFor(() => {
      expect(screen.getByText(/by default/i)).toBeInTheDocument();
    });
  });

  it('shows current group as calendar-assigned when it differs from default group', async () => {
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Aula 1',
        displayName: 'Aula 1',
        defaultGroupId: 'group-default',
        activeGroupId: null,
        currentGroupId: 'group-calendar',
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);

    renderClassrooms();

    await waitFor(() => {
      expect(screen.getByText(/by schedule/i)).toBeInTheDocument();
    });
  });

  it('shows readable current group name from API metadata when the teacher cannot load that group locally', async () => {
    mockGroupsListQuery.mockResolvedValue([]);
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Aula 1',
        displayName: 'Aula 1',
        defaultGroupId: null,
        defaultGroupDisplayName: null,
        activeGroupId: null,
        currentGroupId: 'group-hidden-schedule',
        currentGroupDisplayName: 'Plan Teacher B',
        currentGroupSource: 'schedule',
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);

    renderClassrooms();

    await waitFor(() => {
      expect(screen.getByText(/Plan Teacher B/i)).toBeInTheDocument();
    });
  });

  it('updates default group when user changes "Default group" selector', async () => {
    localStorage.setItem(
      USER_KEY,
      JSON.stringify({
        id: 'admin-1',
        email: 'admin@example.com',
        name: 'Admin',
        roles: [{ role: 'admin' }],
      })
    );
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Aula 1',
        displayName: 'Aula 1',
        defaultGroupId: 'group-default',
        activeGroupId: null,
        currentGroupId: 'group-default',
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);

    renderClassrooms();

    const defaultGroupSelect = await screen.findByLabelText(/default group/i);
    fireEvent.change(defaultGroupSelect, { target: { value: 'group-calendar' } });

    await waitFor(() => {
      expect(mockClassroomsUpdateMutate).toHaveBeenCalledWith({
        id: 'classroom-1',
        defaultGroupId: 'group-calendar',
      });
    });
  });

  it('shows actionable feedback when updating the default group fails with 4xx', async () => {
    localStorage.setItem(
      USER_KEY,
      JSON.stringify({
        id: 'admin-1',
        email: 'admin@example.com',
        name: 'Admin',
        roles: [{ role: 'admin' }],
      })
    );
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Aula 1',
        displayName: 'Aula 1',
        defaultGroupId: 'group-default',
        activeGroupId: null,
        currentGroupId: 'group-default',
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);
    mockClassroomsUpdateMutate.mockRejectedValueOnce(
      new Error('BAD_REQUEST: default group required')
    );

    renderClassrooms();

    const defaultGroupSelect = await screen.findByLabelText(/default group/i);
    fireEvent.change(defaultGroupSelect, { target: { value: '' } });

    expect(
      await screen.findByText('Unable to update the default group. Try again.')
    ).toBeInTheDocument();
  });

  it('surfaces a VirtualBox summary shortcut on Settings when machines have VirtualBox', async () => {
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Aula VM',
        displayName: 'Aula VM',
        defaultGroupId: 'group-default',
        activeGroupId: null,
        currentGroupId: 'group-default',
        status: 'operational',
        machineCount: 5,
        onlineMachineCount: 5,
      },
    ]);
    mockGetVmInternetQuery.mockResolvedValue({
      classroomId: 'classroom-1',
      blockedByDefault: true,
      allowedUntil: null,
      effective: 'blocked',
      classActive: true,
      classEndAvailable: true,
      machines: {
        total: 5,
        blocked: 5,
        allowed: 0,
        withoutVirtualBox: 1,
        pending: [],
        failed: [],
        unconfirmed: 0,
      },
    });

    renderClassrooms();

    const manageButton = await screen.findByRole('button', { name: 'Manage VirtualBox' });
    fireEvent.click(manageButton);

    await waitFor(() => {
      expect(screen.getByRole('tab', { name: /Applications/i })).toHaveAttribute(
        'aria-selected',
        'true'
      );
    });
  });

  it('keeps classroom search usable with extra spaces and uppercase input', async () => {
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Laboratorio Norte',
        displayName: 'Laboratorio Norte',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);

    renderClassrooms();

    expect((await screen.findAllByText('Laboratorio Norte')).length).toBeGreaterThan(0);

    fireEvent.change(screen.getByPlaceholderText('Search classroom...'), {
      target: { value: '   LABORATORIO   NORTE  ' },
    });

    await waitFor(() => {
      expect(screen.getAllByText('Laboratorio Norte').length).toBeGreaterThan(0);
      expect(screen.queryByText('No classrooms found')).not.toBeInTheDocument();
    });
  });

  it('clears detail panel when filters leave the list empty', async () => {
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Laboratorio Norte',
        displayName: 'Laboratorio Norte',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);

    renderClassrooms();

    await screen.findByText('Classroom settings and status');

    fireEvent.change(screen.getByPlaceholderText('Search classroom...'), {
      target: { value: 'no-match-value' },
    });

    expect(screen.getByText('No classrooms found')).toBeInTheDocument();
    expect(screen.queryByText('Classroom settings and status')).not.toBeInTheDocument();
    expect(screen.getByText('No classrooms')).toBeInTheDocument();
  });

  it('forwards the requested initial classroom selection and clears it after mount', async () => {
    const controls = installHookOverrides();
    const defaultViewModel = hookOverrides.useClassroomsViewModel as (
      ...args: unknown[]
    ) => unknown;
    const viewModelSpy = vi.fn((...args: unknown[]) => defaultViewModel(...args));
    hookOverrides.useClassroomsViewModel = viewModelSpy;
    const onInitialSelectedClassroomIdConsumed = vi.fn();

    renderClassrooms({
      initialSelectedClassroomId: 'classroom-2',
      onInitialSelectedClassroomIdConsumed,
    });

    await screen.findByText('Classroom settings and status');

    expect(viewModelSpy).toHaveBeenCalledWith({
      initialSelectedClassroomId: 'classroom-2',
    });
    expect(onInitialSelectedClassroomIdConsumed).toHaveBeenCalledTimes(1);
    expect(controls.setSelectedClassroomId).not.toHaveBeenCalled();
  });

  it('applies a new external classroom selection and detail tab while already mounted', async () => {
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Aula A',
        displayName: 'Aula A',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
      {
        id: 'classroom-2',
        name: 'Aula B',
        displayName: 'Aula B',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);

    const view = renderClassrooms({
      initialSelectedClassroomId: null,
      initialDetailTab: null,
    });

    expect(await screen.findByRole('heading', { level: 2, name: 'Aula A' })).toBeInTheDocument();

    fireEvent.change(screen.getByPlaceholderText('Search classroom...'), {
      target: { value: 'Aula A' },
    });
    await waitFor(() => {
      expect(screen.queryByText('Aula B')).not.toBeInTheDocument();
    });

    view.rerender(
      <Classrooms initialSelectedClassroomId="classroom-2" initialDetailTab={{ tab: 'apps' }} />
    );

    await waitFor(() => {
      const selectedRoom = screen
        .getByTestId('classroom-favorite-toggle-classroom-2')
        .closest('div.rounded-lg');
      expect(selectedRoom).toHaveClass('bg-blue-50');
    });
    expect(screen.getByPlaceholderText('Search classroom...')).toHaveValue('');
    expect(screen.getByRole('tab', { name: /Applications/i })).toHaveAttribute(
      'aria-selected',
      'true'
    );
  });

  it('reports the shown classroom and tab so a host can mirror them', async () => {
    const room = {
      defaultGroupId: null,
      activeGroupId: null,
      currentGroupId: null,
      status: 'operational',
      machineCount: 0,
      onlineMachineCount: 0,
    };
    mockClassroomsListQuery.mockResolvedValue([
      { ...room, id: 'classroom-1', name: 'Aula A', displayName: 'Aula A' },
      { ...room, id: 'classroom-2', name: 'Aula B', displayName: 'Aula B' },
    ]);
    const onSelectedClassroomChange = vi.fn();
    const onActiveTabChange = vi.fn();

    renderClassrooms({
      initialSelectedClassroomId: 'classroom-2',
      onSelectedClassroomChange,
      onActiveTabChange,
    });

    expect(await screen.findByRole('heading', { level: 2, name: 'Aula B' })).toBeInTheDocument();
    expect(onSelectedClassroomChange.mock.calls).toEqual([['classroom-2']]);

    fireEvent.click(screen.getByText('Aula A'));
    await waitFor(() => {
      expect(onSelectedClassroomChange).toHaveBeenLastCalledWith('classroom-1');
    });

    expect(onActiveTabChange).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('tab', { name: /Schedule/i }));
    expect(onActiveTabChange.mock.calls).toEqual([['schedule']]);
  });

  it('does not reapply a requested detail tab after the user switches tabs and selection reloads', async () => {
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Aula A',
        displayName: 'Aula A',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);

    renderClassrooms({
      initialSelectedClassroomId: 'classroom-1',
      initialDetailTab: { tab: 'apps' },
    });

    const settingsTab = await screen.findByRole('tab', { name: /Settings/i });
    const appsTab = screen.getByRole('tab', { name: /Applications/i });
    expect(appsTab).toHaveAttribute('aria-selected', 'true');

    fireEvent.click(settingsTab);
    expect(settingsTab).toHaveAttribute('aria-selected', 'true');

    const search = screen.getByPlaceholderText('Search classroom...');
    fireEvent.change(search, { target: { value: 'no-match' } });
    expect(await screen.findByText('No classrooms found')).toBeInTheDocument();

    fireEvent.change(search, { target: { value: '' } });

    const restoredSettingsTab = await screen.findByRole('tab', { name: /Settings/i });
    expect(restoredSettingsTab).toHaveAttribute('aria-selected', 'true');
    expect(screen.getByRole('tab', { name: /Applications/i })).toHaveAttribute(
      'aria-selected',
      'false'
    );
  });

  it('keeps the classrooms split view constrained so the detail pane can stay visible', async () => {
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Laboratorio Norte',
        displayName: 'Laboratorio Norte',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);

    const { container } = renderClassrooms();

    await screen.findByText('Classroom settings and status');

    const splitView = container.querySelector('[class*="flex-col"][class*="xl:flex-row"]');
    expect(splitView).not.toBeNull();

    const listPane = splitView?.children.item(0);
    const detailPane = splitView?.children.item(1);
    const splitViewTokens = (splitView?.className ?? '').split(/\s+/);

    expect(splitViewTokens).toContain('xl:h-full');
    expect(splitViewTokens).toContain('xl:min-h-0');
    expect(splitViewTokens).toContain('xl:overflow-hidden');
    expect(listPane?.className).toContain('shrink-0');
    expect(listPane?.className).toContain('xl:w-80');
    expect(detailPane?.className).toContain('min-w-0');
  });

  it('only constrains the classrooms split view height from xl upwards', async () => {
    mockClassroomsListQuery.mockResolvedValue([
      {
        id: 'classroom-1',
        name: 'Laboratorio Norte',
        displayName: 'Laboratorio Norte',
        defaultGroupId: null,
        activeGroupId: null,
        currentGroupId: null,
        status: 'operational',
        machineCount: 0,
        onlineMachineCount: 0,
      },
    ]);

    const { container } = renderClassrooms();

    await screen.findByText('Classroom settings and status');

    const splitView = container.querySelector('[class*="flex-col"][class*="xl:flex-row"]');
    expect(splitView).not.toBeNull();

    const splitViewTokens = (splitView?.className ?? '').split(/\s+/);
    const detailPane = splitView?.children.item(1);
    const detailPaneTokens = (detailPane?.className ?? '').split(/\s+/);

    expect(splitViewTokens).toContain('xl:h-full');
    expect(splitViewTokens).toContain('xl:min-h-0');
    expect(splitViewTokens).toContain('xl:overflow-hidden');
    expect(splitViewTokens).not.toContain('h-[calc(100vh-8rem)]');
    expect(detailPaneTokens).toContain('xl:min-h-0');
    expect(detailPaneTokens).toContain('xl:overflow-hidden');
    expect(detailPaneTokens).not.toContain('overflow-y-auto');
  });

  it('shows list loading and retry states when classrooms cannot be loaded yet', () => {
    const loadingControls = installHookOverrides({ isInitialLoading: true });

    renderClassrooms();
    expect(screen.getByText('Loading classrooms...')).toBeInTheDocument();

    const errorControls = installHookOverrides({ loadError: 'Unable to load classrooms' });

    renderClassrooms();
    fireEvent.click(screen.getByText('Retry'));

    expect(screen.getByText('Unable to load classrooms')).toBeInTheDocument();
    expect(errorControls.retryLoad).toHaveBeenCalledTimes(1);
    expect(loadingControls.retryLoad).not.toHaveBeenCalled();
  });

  it('renders the classrooms dialogs and modal flows wired by the parent view', async () => {
    const controls = installHookOverrides({
      newModalOpen: true,
      activeGroupOverwriteOpen: true,
      scheduleFormOpen: true,
      oneOffFormOpen: true,
      deleteDialogOpen: true,
      scheduleDeleteOpen: true,
      enrollPlatform: 'linux',
    });

    renderClassrooms();

    expect((await screen.findAllByText('Laboratorio Norte')).length).toBeGreaterThan(0);
    expect(screen.getByText('Name is required')).toBeInTheDocument();
    expect(screen.getByTestId('schedule-form-modal')).toBeInTheDocument();
    expect(screen.getByTestId('one-off-schedule-form-modal')).toBeInTheDocument();
    expect(screen.getByText('Replace active group')).toBeInTheDocument();
    expect(screen.getByText('Delete classroom')).toBeInTheDocument();
    expect(screen.getByText('Delete schedule')).toBeInTheDocument();
    expect(
      screen.getByText(/curl -fsSL https:\/\/example\.com\/install\.sh \| bash/i)
    ).toBeInTheDocument();
    expect(screen.getByText(/auto-update via APT/i)).toBeInTheDocument();

    fireEvent.change(screen.getByPlaceholderText('E.g. Lab C'), {
      target: { value: 'Laboratorio Creativo' },
    });
    const groupSelect = screen
      .getAllByRole('combobox')
      .find((element) => (element as HTMLSelectElement).options[0].textContent === 'No group');
    if (!groupSelect) {
      throw new Error('Expected the new classroom modal to render a group selector');
    }
    fireEvent.change(groupSelect, {
      target: { value: 'group-next' },
    });
    fireEvent.click(screen.getByText('Create classroom'));
    fireEvent.click(screen.getByText('South Classroom'));
    fireEvent.click(screen.getByText('Replace'));
    fireEvent.click(screen.getByText('Save schedule'));
    fireEvent.click(screen.getByText('Close weekly schedule'));
    fireEvent.click(screen.getByText('Save one-off schedule'));
    fireEvent.click(screen.getByText('Close one-off schedule'));
    fireEvent.click(screen.getByText('Windows'));
    fireEvent.click(screen.getByLabelText('Copy to clipboard'));
    fireEvent.click(screen.getAllByText('Delete')[0]);
    fireEvent.click(screen.getAllByText('Delete')[1]);
    fireEvent.click(screen.getByText('Close'));
    fireEvent.click(screen.getAllByText('Cancel')[0]);

    expect(controls.setSelectedClassroomId).toHaveBeenCalledWith('classroom-2');
    expect(controls.setNewModalName).toHaveBeenCalledWith('Laboratorio Creativo');
    expect(controls.setNewModalGroup).toHaveBeenCalledWith('group-next');
    expect(controls.createNewModal).toHaveBeenCalledTimes(1);
    expect(controls.confirmOverwrite).toHaveBeenCalledTimes(1);
    expect(controls.closeScheduleForm).toHaveBeenCalledTimes(1);
    expect(controls.closeOneOffForm).toHaveBeenCalledTimes(1);
    expect(controls.selectPlatform).toHaveBeenCalledWith('windows');
    expect(controls.copyEnrollCommand).toHaveBeenCalledTimes(1);
    expect(controls.confirmDeleteDialog).toHaveBeenCalledTimes(1);
    expect(controls.confirmScheduleDelete).toHaveBeenCalledTimes(1);
    expect(controls.closeEnrollModal).toHaveBeenCalledTimes(1);
    expect(controls.closeNewModal).toHaveBeenCalledTimes(1);

    await waitFor(() => {
      expect(controls.refetchClassrooms).toHaveBeenCalled();
    });
  });

  it('renders the windows enrollment copy state when the install modal is open', async () => {
    installHookOverrides({
      enrollPlatform: 'windows',
      enrollCopied: true,
    });

    renderClassrooms();

    expect(await screen.findByText(/powershell -File install-agent\.ps1/i)).toBeInTheDocument();
    expect(screen.getByText(/Run PowerShell as Admin/i)).toBeInTheDocument();
    expect(screen.getByText('Copied')).toBeInTheDocument();
  });

  it('warns when a groupless classroom will register machines with unrestricted browsing', async () => {
    installHookOverrides({
      selectedClassroom: {
        defaultGroupId: null,
        defaultGroupDisplayName: null,
        currentGroupId: null,
        currentGroupDisplayName: null,
        currentGroupSource: 'none',
      },
    });

    renderClassrooms();

    expect(
      await screen.findByText(/unrestricted browsing until a group is assigned/i)
    ).toBeInTheDocument();
  });

  it('lets the host expose the delete dialog to a non-admin user', async () => {
    installHookOverrides({ admin: false });

    renderClassrooms({ canDeleteClassroom: true });

    expect(await screen.findByRole('button', { name: /Delete classroom/i })).toBeInTheDocument();
  });

  describe('Applications tab', () => {
    beforeEach(() => {
      mockListApprovedAppsQuery.mockResolvedValue([]);
      mockListAppRequestsQuery.mockResolvedValue([]);
      mockGetVmInternetQuery.mockResolvedValue({
        classroomId: 'classroom-1',
        blockedByDefault: true,
        allowedUntil: null,
        effective: 'blocked',
        classActive: true,
        classEndAvailable: true,
        machines: {
          total: 0,
          blocked: 0,
          allowed: 0,
          withoutVirtualBox: 0,
          pending: [],
          failed: [],
          unconfirmed: 0,
        },
      });
    });

    const openAppsTab = () => {
      installHookOverrides({ admin: false });
      renderClassrooms();
      fireEvent.click(screen.getByRole('tab', { name: /Applications/i }));
      return screen.getByRole('tabpanel', { name: /Applications/i });
    };

    it('shows the virtual machines card above the application cards', async () => {
      mockListAppRequestsQuery.mockResolvedValue([]);
      const panel = openAppsTab();

      const vmCard = await within(panel).findByTestId('classroom-vm-internet-card');
      const appsCard = within(panel).getByTestId('classroom-apps-card');
      expect(vmCard.compareDocumentPosition(appsCard)).toBe(Node.DOCUMENT_POSITION_FOLLOWING);
      expect(await within(vmCard).findByRole('button', { name: 'Allow…' })).toBeInTheDocument();
      expect(screen.getByRole('tab', { name: /Applications/i })).toHaveTextContent(
        /^Applications$/
      );
    });

    it('keeps the applications usable while the virtual machines card is slow', async () => {
      mockGetVmInternetQuery.mockReturnValue(new Promise(() => undefined));
      const panel = openAppsTab();
      expect(await within(panel).findByText('No pending application requests')).toBeInTheDocument();
    });

    it('keeps the applications usable when the virtual machines card fails', async () => {
      mockGetVmInternetQuery.mockRejectedValue(new Error('offline'));
      const panel = openAppsTab();

      expect(await within(panel).findByRole('alert')).toHaveTextContent(/virtual machines/);
      expect(await within(panel).findByText('No pending application requests')).toBeInTheDocument();
    });

    it('keeps the virtual machines card usable while applications are slow or failing', async () => {
      mockListApprovedAppsQuery.mockReturnValue(new Promise(() => undefined));
      const panel = openAppsTab();

      expect(await within(panel).findByRole('button', { name: 'Allow…' })).toBeEnabled();
    });

    it('keeps the virtual machines card usable when applications fail', async () => {
      mockListApprovedAppsQuery.mockRejectedValue(new Error('offline'));
      const panel = openAppsTab();

      expect(await within(panel).findByRole('button', { name: 'Allow…' })).toBeEnabled();
      expect(
        (await within(panel).findAllByText('Could not load applications')).length
      ).toBeGreaterThan(0);
    });
  });

  describe('as two screens below xl', () => {
    const room = (id: string, name: string) => ({
      id,
      name,
      displayName: name,
      defaultGroupId: null,
      activeGroupId: null,
      currentGroupId: null,
      status: 'operational',
      machineCount: 0,
      onlineMachineCount: 0,
    });
    const ROOMS = [room('classroom-1', 'Aula 1'), room('classroom-2', 'Aula 2')];

    beforeEach(() => {
      mockClassroomsListQuery.mockResolvedValue(ROOMS);
      localStorage.setItem(USER_KEY, JSON.stringify({ roles: [{ role: 'admin' }] }));
    });

    const panes = (container: HTMLElement) => {
      const [list, detail] = Array.from(container.firstElementChild?.children ?? []);
      return { list, detail };
    };
    const expectScreen = (container: HTMLElement, screenName: 'list' | 'detail') => {
      const { list, detail } = panes(container);
      const [shown, hidden] = screenName === 'list' ? [list, detail] : [detail, list];
      expect(shown).not.toHaveClass('hidden');
      expect(hidden).toHaveClass('hidden', 'xl:flex');
    };
    const backBarButton = () => screen.getByRole('button', { name: 'Classrooms' });
    const findCard = (name: string) => screen.findByRole('button', { name });

    it('opens a tapped classroom and goes back from its bar', async () => {
      const onOpenClassroom = vi.fn();
      const onCloseDetail = vi.fn();
      const { container } = renderClassrooms({ onOpenClassroom, onCloseDetail });
      const card = await findCard('Aula 2');
      expectScreen(container, 'list');
      expect(onOpenClassroom).not.toHaveBeenCalled();

      fireEvent.click(card);

      expectScreen(container, 'detail');
      expect(onOpenClassroom).toHaveBeenCalledWith('classroom-2');
      expect(screen.getByTitle('Aula 2')).toBeInTheDocument();
      expect(document.activeElement).toBe(backBarButton());

      fireEvent.click(backBarButton());

      expectScreen(container, 'list');
      expect(onCloseDetail).toHaveBeenCalledTimes(1);
      expect(document.activeElement).toBe(card);
    });

    it('keeps the list search while a detail is open', async () => {
      const { container } = renderClassrooms();
      await findCard('Aula 2');
      const search = screen.getByPlaceholderText('Search classroom...');
      fireEvent.change(search, { target: { value: 'aula 2' } });

      fireEvent.click(await findCard('Aula 2'));
      fireEvent.click(backBarButton());

      expectScreen(container, 'list');
      expect(screen.getByPlaceholderText('Search classroom...')).toBe(search);
      expect(search).toHaveValue('aula 2');
    });

    it('shows the classroom the host says is open', async () => {
      const { container, rerender } = renderClassrooms({ openClassroomId: 'classroom-2' });
      await findCard('Aula 2');
      expectScreen(container, 'detail');
      expect(screen.getByTitle('Aula 2')).toBeInTheDocument();

      rerender(<Classrooms openClassroomId={null} />);

      expectScreen(container, 'list');
    });

    it('closes the detail of a requested classroom that is not in the list', async () => {
      const onCloseDetail = vi.fn();
      const onOpenClassroom = vi.fn();
      const { container } = renderClassrooms({
        openClassroomId: 'gone',
        onCloseDetail,
        onOpenClassroom,
      });

      await waitFor(() => expect(onCloseDetail).toHaveBeenCalledTimes(1));
      expectScreen(container, 'list');
      expect(onOpenClassroom).not.toHaveBeenCalled();
    });

    it('closes the detail of a requested classroom when the list is empty', async () => {
      mockClassroomsListQuery.mockResolvedValue([]);
      const onCloseDetail = vi.fn();
      renderClassrooms({ openClassroomId: 'gone', onCloseDetail });

      await waitFor(() => expect(onCloseDetail).toHaveBeenCalledTimes(1));
    });

    it('keeps the request while the list cannot be loaded', async () => {
      mockClassroomsListQuery.mockRejectedValue(new Error('down'));
      const onCloseDetail = vi.fn();
      const { container } = renderClassrooms({
        openClassroomId: 'classroom-2',
        onCloseDetail,
      });

      expect(await screen.findByRole('button', { name: /retry/i })).toBeInTheDocument();
      expectScreen(container, 'list');
      expect(onCloseDetail).not.toHaveBeenCalled();
    });

    it('closes the detail of a classroom after deleting it', async () => {
      vi.mocked(trpc.classrooms.delete.mutate).mockImplementation(() => {
        mockClassroomsListQuery.mockResolvedValue([ROOMS[0]]);
        return Promise.resolve({ success: true });
      });
      const onCloseDetail = vi.fn();
      const { container } = renderClassrooms({ onCloseDetail });
      fireEvent.click(await findCard('Aula 2'));

      fireEvent.click(screen.getByRole('button', { name: /Delete classroom/i }));
      fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: /^Delete/i }));

      await waitFor(() => expect(onCloseDetail).toHaveBeenCalledTimes(1));
      expectScreen(container, 'list');
    });

    it('opens the classroom it has just created', async () => {
      vi.mocked(trpc.classrooms.create.mutate).mockImplementation(() => {
        mockClassroomsListQuery.mockResolvedValue([...ROOMS, room('classroom-3', 'Aula 3')]);
        return Promise.resolve({ id: 'classroom-3' } as never);
      });
      const onOpenClassroom = vi.fn();
      const { container } = renderClassrooms({ onOpenClassroom });
      await findCard('Aula 2');

      fireEvent.click(screen.getByTestId('classrooms-new-button'));
      const dialog = screen.getByRole('dialog');
      fireEvent.change(within(dialog).getByRole('textbox'), { target: { value: 'Aula 3' } });
      fireEvent.click(within(dialog).getByRole('button', { name: /create/i }));

      await waitFor(() => expect(onOpenClassroom).toHaveBeenCalledWith('classroom-3'));
      expectScreen(container, 'detail');
      expect(screen.getByTitle('Aula 3')).toBeInTheDocument();
    });

    it('does not take the user back to a classroom created after they moved on', async () => {
      let finish: (value: never) => void = () => undefined;
      vi.mocked(trpc.classrooms.create.mutate).mockImplementation(
        () =>
          new Promise((resolve) => {
            finish = resolve;
          })
      );
      const onOpenClassroom = vi.fn();
      const { container, rerender } = renderClassrooms({ openClassroomId: null, onOpenClassroom });
      await findCard('Aula 2');
      fireEvent.click(screen.getByTestId('classrooms-new-button'));
      const dialog = screen.getByRole('dialog');
      fireEvent.change(within(dialog).getByRole('textbox'), { target: { value: 'Aula 3' } });
      fireEvent.click(within(dialog).getByRole('button', { name: /create/i }));

      rerender(<Classrooms openClassroomId="classroom-2" onOpenClassroom={onOpenClassroom} />);
      mockClassroomsListQuery.mockResolvedValue([...ROOMS, room('classroom-3', 'Aula 3')]);
      await act(async () => {
        finish({ id: 'classroom-3' } as never);
        await Promise.resolve();
      });

      await findCard('Aula 3');
      await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument());
      expect(onOpenClassroom).not.toHaveBeenCalled();
      expectScreen(container, 'detail');
      expect(screen.getByTitle('Aula 2')).toBeInTheDocument();
    });

    it('does not take the user back to a classroom whose change ends late', async () => {
      let finish: (value: unknown) => void = () => undefined;
      mockClassroomsUpdateMutate.mockImplementation(
        () =>
          new Promise((resolve) => {
            finish = resolve;
          })
      );
      const onCloseDetail = vi.fn();
      const { container } = renderClassrooms({ onCloseDetail });
      fireEvent.click(await findCard('Aula 1'));
      fireEvent.change(await screen.findByLabelText(/default group/i), {
        target: { value: 'group-calendar' },
      });
      await waitFor(() => expect(mockClassroomsUpdateMutate).toHaveBeenCalled());
      fireEvent.click(backBarButton());
      fireEvent.click(await findCard('Aula 2'));
      const reads = mockClassroomsListQuery.mock.calls.length;

      await act(async () => {
        finish({});
        await Promise.resolve();
      });
      await waitFor(() => expect(mockClassroomsListQuery.mock.calls.length).toBeGreaterThan(reads));
      await act(() => new Promise<void>((resolve) => setTimeout(resolve, 20)));

      expectScreen(container, 'detail');
      expect(screen.getByTitle('Aula 2')).toBeInTheDocument();
      expect(onCloseDetail).toHaveBeenCalledTimes(1);
    });

    it('does not take the user back to the list when a deletion ends late', async () => {
      const rooms = [...ROOMS, room('classroom-3', 'Aula 3')];
      mockClassroomsListQuery.mockResolvedValue(rooms);
      let finish: (value: { success: true }) => void = () => undefined;
      vi.mocked(trpc.classrooms.delete.mutate).mockImplementation(
        () =>
          new Promise((resolve) => {
            finish = resolve;
          })
      );
      const onCloseDetail = vi.fn();
      const { container, rerender } = renderClassrooms({
        openClassroomId: 'classroom-1',
        onCloseDetail,
      });
      await screen.findByTitle('Aula 1');
      fireEvent.click(screen.getByRole('button', { name: /Delete classroom/i }));
      fireEvent.click(within(screen.getByRole('dialog')).getByRole('button', { name: /^Delete/i }));
      rerender(<Classrooms openClassroomId={null} onCloseDetail={onCloseDetail} />);
      rerender(<Classrooms openClassroomId="classroom-3" onCloseDetail={onCloseDetail} />);

      mockClassroomsListQuery.mockResolvedValue(rooms.slice(1));
      await act(async () => {
        finish({ success: true });
        await Promise.resolve();
      });
      await waitFor(() =>
        expect(screen.queryByRole('button', { name: 'Aula 1' })).not.toBeInTheDocument()
      );
      await act(() => new Promise<void>((resolve) => setTimeout(resolve, 20)));

      expectScreen(container, 'detail');
      expect(screen.getByTitle('Aula 3')).toBeInTheDocument();
      expect(onCloseDetail).not.toHaveBeenCalled();
    });

    it('asks once for the data of the classroom the user switches to', async () => {
      mockListApprovedAppsQuery.mockResolvedValue([]);
      mockListAppRequestsQuery.mockResolvedValue([]);
      renderClassrooms();
      fireEvent.click(await findCard('Aula 1'));
      await act(() => new Promise<void>((resolve) => setTimeout(resolve, 20)));
      const reads = [mockGetVmInternetQuery, mockListApprovedAppsQuery, mockListAppRequestsQuery];
      reads.forEach((read) => read.mockClear());

      fireEvent.click(await findCard('Aula 2'));
      await act(() => new Promise<void>((resolve) => setTimeout(resolve, 20)));

      expect(reads.map((read) => read.mock.calls.length)).toEqual([1, 1, 1]);
    });

    it('opens nothing when the view is gone before the classroom is created', async () => {
      let finish: (value: never) => void = () => undefined;
      vi.mocked(trpc.classrooms.create.mutate).mockImplementation(
        () =>
          new Promise((resolve) => {
            finish = resolve;
          })
      );
      const onOpenClassroom = vi.fn();
      const { unmount } = renderClassrooms({ onOpenClassroom });
      await findCard('Aula 2');
      fireEvent.click(screen.getByTestId('classrooms-new-button'));
      const dialog = screen.getByRole('dialog');
      fireEvent.change(within(dialog).getByRole('textbox'), { target: { value: 'Aula 3' } });
      fireEvent.click(within(dialog).getByRole('button', { name: /create/i }));

      unmount();
      mockClassroomsListQuery.mockResolvedValue([...ROOMS, room('classroom-3', 'Aula 3')]);
      await act(async () => {
        finish({ id: 'classroom-3' } as never);
        await Promise.resolve();
      });
      await act(() => new Promise<void>((resolve) => setTimeout(resolve, 20)));

      expect(onOpenClassroom).not.toHaveBeenCalled();
    });

    it('does not close the open classroom while the list is being fetched again', async () => {
      mockClassroomsListQuery.mockResolvedValue([ROOMS[0]]);
      const onCloseDetail = vi.fn();
      const { rerender } = renderClassrooms({ openClassroomId: null, onCloseDetail });
      await findCard('Aula 1');
      let finish: (value: unknown) => void = () => undefined;
      mockClassroomsListQuery.mockImplementation(
        () =>
          new Promise((resolve) => {
            finish = resolve;
          })
      );
      act(() => {
        void queryClient?.refetchQueries({ queryKey: ['classrooms.list'] });
      });
      await waitFor(() => expect(queryClient?.isFetching()).toBe(1));

      rerender(<Classrooms openClassroomId="classroom-2" onCloseDetail={onCloseDetail} />);
      expect(onCloseDetail).not.toHaveBeenCalled();

      await act(async () => {
        finish(ROOMS);
        await Promise.resolve();
      });

      expect(await screen.findByTitle('Aula 2')).toBeInTheDocument();
      expect(onCloseDetail).not.toHaveBeenCalled();
    });

    describe('with a host that commits what it is asked in a later task', () => {
      interface Commit {
        open: string | null;
        detail: string | null;
      }

      /** Stands for a host whose state is its URL. */
      function renderLateHost(initial: string | null) {
        const commits: Commit[] = [];
        const listFocus: string[] = [];
        const onCloseDetail = vi.fn();
        const current = { open: initial };
        const host = {
          navigate: (() => undefined) as (classroomId: string | null) => void,
          request: (() => undefined) as (classroomId: string) => void,
        };
        const later = (action: () => void) => void setTimeout(action, 0);
        const record = () => {
          const detail = document.querySelector('[data-testid="late-host"]')?.firstElementChild
            ?.children[1];
          if (!detail) return;
          commits.push({
            open: current.open,
            detail: detail.classList.contains('hidden')
              ? null
              : (detail.querySelector('p[title]')?.getAttribute('title') ?? '(empty)'),
          });
        };

        function Host() {
          const [open, setOpen] = useState(initial);
          const [request, setRequest] = useState<{
            id: string;
            tab: ClassroomDetailTabRequest;
          } | null>(null);
          current.open = open;
          host.navigate = setOpen;
          host.request = (id) => {
            setRequest({ id, tab: { tab: 'apps' } });
            later(() => setOpen(id));
          };

          return (
            <div data-testid="late-host">
              <Profiler id="classrooms" onRender={record}>
                <Classrooms
                  openClassroomId={open}
                  initialSelectedClassroomId={request?.id ?? null}
                  initialDetailTab={request?.tab ?? null}
                  onInitialSelectedClassroomIdConsumed={() => setRequest(null)}
                  onOpenClassroom={(id) => later(() => setOpen(id))}
                  onCloseDetail={() => {
                    onCloseDetail();
                    later(() => setOpen(null));
                  }}
                />
              </Profiler>
            </div>
          );
        }

        const rendered = renderWithQueryClient(<Host />);
        queryClient = rendered.queryClient;
        rendered.container.addEventListener('focusin', (event) => {
          const target = event.target as HTMLElement;
          if (
            target.matches(
              '[data-classroom-id], [data-classroom-search], [data-classroom-list-heading]'
            )
          ) {
            listFocus.push(target.textContent);
          }
        });
        return { commits, listFocus, onCloseDetail, host };
      }

      const names: Record<string, string> = { 'classroom-1': 'Aula 1', 'classroom-2': 'Aula 2' };
      const expectOnlyTheOpenOne = (commits: Commit[]) => {
        const wrong = commits.filter(
          ({ open, detail }) => detail !== null && detail !== names[open ?? '']
        );
        expect(wrong).toEqual([]);
      };
      const layout = () => screen.getByTestId('late-host').firstElementChild as HTMLElement;
      const settle = () => act(() => new Promise<void>((resolve) => setTimeout(resolve, 20)));
      const waitForScreen = (name: 'list' | 'detail') =>
        waitFor(() => {
          const detail = layout().children[1];
          expect(detail.classList.contains('hidden')).toBe(name === 'list');
        });
      const search = () => screen.getByPlaceholderText('Search classroom...');

      it('never shows another classroom after deleting the open one', async () => {
        vi.mocked(trpc.classrooms.delete.mutate).mockImplementation(() => {
          mockClassroomsListQuery.mockResolvedValue([ROOMS[0]]);
          return Promise.resolve({ success: true });
        });
        const { commits, onCloseDetail } = renderLateHost(null);
        fireEvent.click(await findCard('Aula 2'));
        await waitForScreen('detail');

        fireEvent.click(screen.getByRole('button', { name: /Delete classroom/i }));
        fireEvent.click(
          within(screen.getByRole('dialog')).getByRole('button', { name: /^Delete/i })
        );
        await waitFor(() => expect(onCloseDetail).toHaveBeenCalled());
        await settle();

        await waitForScreen('list');
        expect(onCloseDetail).toHaveBeenCalledTimes(1);
        expectOnlyTheOpenOne(commits);
      });

      it('never shows a classroom for an unknown one reached by a link', async () => {
        const { commits, onCloseDetail } = renderLateHost('gone');
        await findCard('Aula 2');
        await settle();

        await waitForScreen('list');
        expect(onCloseDetail).toHaveBeenCalledTimes(1);
        expect(commits.filter(({ detail }) => detail !== null)).toEqual([]);
      });

      it.each(['the bar', 'the browser'])(
        'opens the right classroom going Forward after going back with %s',
        async (way) => {
          const { commits, host, onCloseDetail } = renderLateHost(null);
          fireEvent.click(await findCard('Aula 1'));
          await waitForScreen('detail');

          if (way === 'the bar') {
            fireEvent.click(backBarButton());
            fireEvent.click(backBarButton());
          } else {
            act(() => host.navigate(null));
          }
          await settle();
          await waitForScreen('list');
          fireEvent.change(search(), { target: { value: 'aula 2' } });
          await settle();

          act(() => host.navigate('classroom-1'));
          await settle();

          await waitForScreen('detail');
          expect(screen.getByTitle('Aula 1')).toBeInTheDocument();
          expect(search()).toHaveValue('');
          expect(onCloseDetail).toHaveBeenCalledTimes(way === 'the bar' ? 1 : 0);
          expectOnlyTheOpenOne(commits);
        }
      );

      it('goes from one classroom to a requested one without passing through the list', async () => {
        const { commits, listFocus, host } = renderLateHost(null);
        fireEvent.click(await findCard('Aula 1'));
        await waitForScreen('detail');
        const before = commits.length;
        listFocus.length = 0;

        act(() => host.request('classroom-2'));
        await settle();

        expect(screen.getByTitle('Aula 2')).toBeInTheDocument();
        expect(commits.slice(before).filter(({ detail }) => detail === null)).toEqual([]);
        expect(listFocus).toEqual([]);
        expect(document.activeElement).toBe(backBarButton());
        expectOnlyTheOpenOne(commits);
      });
    });

    describe('leaving a classroom', () => {
      const openTab = (name: RegExp) => fireEvent.click(screen.getByRole('tab', { name }));
      const dialogs = () =>
        [
          ...screen.queryAllByRole('dialog'),
          ...screen.queryAllByTestId('schedule-form-modal'),
          ...screen.queryAllByTestId('one-off-schedule-form-modal'),
        ].length;

      beforeEach(() => {
        mockClassroomsListQuery.mockResolvedValue([
          {
            ...room('classroom-1', 'Aula 1'),
            machineCount: 1,
            onlineMachineCount: 1,
            machines: [{ id: 'm1', hostname: 'pc-01', lastSeen: null, status: 'online' }],
          },
          ROOMS[1],
        ]);
        mockSchedulesByClassroomQuery.mockResolvedValue({
          schedules: [],
          oneOffSchedules: [
            {
              id: 'one-off-1',
              classroomId: 'classroom-1',
              startAt: '2020-01-06T08:00:00Z',
              endAt: '2020-01-06T09:00:00Z',
              groupId: 'group-1',
              teacherId: 'teacher-1',
              recurrence: 'one_off',
              createdAt: '2026-01-01T00:00:00Z',
              isMine: true,
              canEdit: true,
            },
          ],
        });
        mockListApprovedAppsQuery.mockResolvedValue([]);
        mockListAppRequestsQuery.mockResolvedValue([
          {
            id: 'request-1',
            productName: 'Product',
            publisherOrganization: 'Vendor',
            displayName: 'Product',
            sampleBinary: 'product.exe',
            requestCount: 1,
            machineHostnames: [],
          },
        ]);
        vi.stubGlobal(
          'fetch',
          vi.fn(() =>
            Promise.resolve({
              ok: true,
              json: () => Promise.resolve({ success: true, enrollmentToken: 'ticket' }),
            })
          )
        );
      });

      afterEach(() => {
        vi.unstubAllGlobals();
      });

      const openers: [string, () => Promise<void> | void][] = [
        [
          'weekly schedule',
          () => {
            openTab(/Schedule/i);
            fireEvent.click(screen.getByRole('button', { name: 'Weekly' }));
          },
        ],
        [
          'one-off schedule',
          () => {
            openTab(/Schedule/i);
            fireEvent.click(screen.getByRole('button', { name: 'One-off' }));
          },
        ],
        [
          'schedule removal',
          async () => {
            openTab(/Schedule/i);
            fireEvent.click(await screen.findByRole('button', { name: 'Delete' }));
          },
        ],
        [
          'classroom removal',
          () => fireEvent.click(screen.getByRole('button', { name: /Delete classroom/i })),
        ],
        [
          'installation',
          () => {
            openTab(/Computers/i);
            fireEvent.click(screen.getByRole('button', { name: 'Install computers' }));
          },
        ],
        [
          'exemption',
          () => {
            openTab(/Computers/i);
            fireEvent.click(screen.getByRole('checkbox', { name: 'Select pc-01' }));
            fireEvent.click(screen.getByRole('button', { name: 'Exempt selected (1)' }));
          },
        ],
        [
          'computer removal',
          () => {
            openTab(/Computers/i);
            fireEvent.click(screen.getByRole('button', { name: 'More actions for pc-01' }));
            fireEvent.click(screen.getByRole('menuitem', { name: /Remove/ }));
          },
        ],
        [
          'application approval',
          async () => {
            openTab(/Applications/i);
            fireEvent.click(await screen.findByRole('button', { name: 'Approve' }));
          },
        ],
      ];

      it.each(openers)('closes the %s dialog', async (_name, open) => {
        const { rerender } = renderClassrooms({ openClassroomId: 'classroom-1' });
        await screen.findByTitle('Aula 1');
        await open();
        await waitFor(() => expect(dialogs()).toBe(1));

        rerender(<Classrooms openClassroomId={null} />);

        await waitFor(() => expect(dialogs()).toBe(0));
        rerender(<Classrooms openClassroomId="classroom-1" />);
        expect(dialogs()).toBe(0);
      });

      it.each(openers)(
        'closes the %s dialog on a switch to another classroom',
        async (_name, open) => {
          const { rerender } = renderClassrooms({ openClassroomId: 'classroom-1' });
          await screen.findByTitle('Aula 1');
          await open();
          await waitFor(() => expect(dialogs()).toBe(1));

          rerender(<Classrooms openClassroomId="classroom-2" />);

          await screen.findByTitle('Aula 2');
          await waitFor(() => expect(dialogs()).toBe(0));
          rerender(<Classrooms openClassroomId="classroom-1" />);
          await screen.findByTitle('Aula 1');
          expect(dialogs()).toBe(0);
        }
      );

      it('closes the dialogs where both panes are shown too', async () => {
        vi.stubGlobal('matchMedia', () => ({ matches: true }));
        const { rerender } = renderClassrooms({ openClassroomId: 'classroom-1' });
        await screen.findByTitle('Aula 1');
        openTab(/Schedule/i);
        fireEvent.click(screen.getByRole('button', { name: 'Weekly' }));

        rerender(<Classrooms openClassroomId={null} />);

        expect(dialogs()).toBe(0);
      });

      it('keeps the new classroom dialog', async () => {
        const { rerender } = renderClassrooms({ openClassroomId: 'classroom-1' });
        await screen.findByTitle('Aula 1');
        fireEvent.click(screen.getByTestId('classrooms-new-button'));

        rerender(<Classrooms openClassroomId={null} />);

        expect(dialogs()).toBe(1);
      });

      it('does not open the installation dialog for a ticket that arrives afterwards', async () => {
        let finish: (value: unknown) => void = () => undefined;
        vi.stubGlobal(
          'fetch',
          vi.fn(
            () =>
              new Promise((resolve) => {
                finish = resolve;
              })
          )
        );
        const { rerender } = renderClassrooms({ openClassroomId: 'classroom-1' });
        await screen.findByTitle('Aula 1');
        openTab(/Computers/i);
        fireEvent.click(screen.getByRole('button', { name: 'Install computers' }));

        rerender(<Classrooms openClassroomId={null} />);
        await act(async () => {
          finish({
            ok: true,
            json: () => Promise.resolve({ success: true, enrollmentToken: 'ticket' }),
          });
          await Promise.resolve();
        });

        expect(dialogs()).toBe(0);
      });
    });

    it('focuses the requested tab of the classroom that is already open', async () => {
      const { rerender } = renderClassrooms({ openClassroomId: 'classroom-2' });
      await screen.findByTitle('Aula 2');
      expect(document.activeElement).toBe(backBarButton());

      rerender(
        <Classrooms
          openClassroomId="classroom-2"
          initialSelectedClassroomId="classroom-2"
          initialDetailTab={{ tab: 'apps' }}
        />
      );

      expect(document.activeElement).toBe(screen.getByRole('tab', { name: /Applications/i }));
    });

    it('keeps the focus on the bar when a request opens another classroom', async () => {
      const { rerender } = renderClassrooms({ openClassroomId: 'classroom-1' });
      await screen.findByTitle('Aula 1');

      rerender(
        <Classrooms
          openClassroomId="classroom-2"
          initialSelectedClassroomId="classroom-2"
          initialDetailTab={{ tab: 'apps' }}
        />
      );

      expect(screen.getByRole('tab', { name: /Applications/i })).toHaveAttribute(
        'aria-selected',
        'true'
      );
      expect(document.activeElement).toBe(backBarButton());
    });
  });
});
