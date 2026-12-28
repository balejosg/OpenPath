import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, screen, waitFor, within } from '@testing-library/react';

import TeacherDashboard from '../TeacherDashboard';
import { renderWithQueryClient } from '../../test-utils/query';
import type { ClassroomListItem } from '../../lib/classrooms';
import type { OneOffScheduleWithPermissions, ScheduleWithPermissions } from '../../types';

let queryClient: ReturnType<typeof renderWithQueryClient>['queryClient'] | null = null;
const RealDate = Date;

type MockClassroomListItem = ClassroomListItem & {
  defaultGroupDisplayName?: string | null;
  currentGroupDisplayName?: string | null;
};

const {
  mockClassroomsListQuery,
  mockGroupsListQuery,
  mockListMineQuery,
  mockSetActiveGroup,
  mockSchedulesCreate,
  mockSchedulesCreateOneOff,
  mockSchedulesUpdate,
  mockSchedulesUpdateOneOff,
  mockSchedulesDelete,
  mockReportError,
  mockListFavorites,
} = vi.hoisted(() => ({
  mockListFavorites: vi.fn(),
  mockClassroomsListQuery: vi.fn(),
  mockGroupsListQuery: vi.fn(),
  mockListMineQuery: vi.fn(),
  mockSetActiveGroup: vi.fn(),
  mockSchedulesCreate: vi.fn(),
  mockSchedulesCreateOneOff: vi.fn(),
  mockSchedulesUpdate: vi.fn(),
  mockSchedulesUpdateOneOff: vi.fn(),
  mockSchedulesDelete: vi.fn(),
  mockReportError: vi.fn(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    classrooms: {
      list: { query: (): unknown => mockClassroomsListQuery() },
      setActiveGroup: { mutate: (input: unknown): unknown => mockSetActiveGroup(input) },
      listFavorites: { query: (): unknown => mockListFavorites() },
      setFavorite: { mutate: vi.fn() },
    },
    groups: {
      list: { query: (): unknown => mockGroupsListQuery() },
    },
    schedules: {
      listMine: { query: (): unknown => mockListMineQuery() },
      create: { mutate: (input: unknown): unknown => mockSchedulesCreate(input) },
      createOneOff: { mutate: (input: unknown): unknown => mockSchedulesCreateOneOff(input) },
      update: { mutate: (input: unknown): unknown => mockSchedulesUpdate(input) },
      updateOneOff: { mutate: (input: unknown): unknown => mockSchedulesUpdateOneOff(input) },
      delete: { mutate: (input: unknown): unknown => mockSchedulesDelete(input) },
    },
  },
}));

vi.mock('../../lib/reportError', () => ({
  reportError: mockReportError,
}));

vi.mock('../../components/ScheduleFormModal', () => ({
  default: ({
    schedule,
    defaultClassroomId,
    error,
    onSave,
    onClose,
  }: {
    schedule: ScheduleWithPermissions | null;
    defaultClassroomId?: string;
    error?: string;
    onSave: (data: {
      classroomId?: string;
      dayOfWeek: number;
      startTime: string;
      endTime: string;
      groupId: string;
    }) => void;
    onClose: () => void;
  }) => (
    <div data-testid="schedule-form-modal">
      Weekly schedule:{schedule?.id ?? 'nuevo'}
      {error ? <p>{error}</p> : null}
      <button
        onClick={() =>
          onSave({
            ...(defaultClassroomId ? { classroomId: defaultClassroomId } : {}),
            dayOfWeek: 4,
            startTime: '10:00',
            endTime: '11:00',
            groupId: 'group-2',
          })
        }
      >
        Save weekly schedule
      </button>
      <button onClick={onClose}>Close weekly schedule</button>
    </div>
  ),
}));

vi.mock('../../components/OneOffScheduleFormModal', () => ({
  default: ({
    schedule,
    defaultClassroomId,
    error,
    onSave,
    onClose,
  }: {
    schedule: OneOffScheduleWithPermissions | null;
    defaultClassroomId?: string;
    error?: string;
    onSave: (data: {
      classroomId?: string;
      startAt: string;
      endAt: string;
      groupId: string;
    }) => void;
    onClose: () => void;
  }) => (
    <div data-testid="one-off-schedule-form-modal">
      One-off schedule:{schedule?.id ?? 'nuevo'}
      {error ? <p>{error}</p> : null}
      <button
        onClick={() =>
          onSave({
            ...(defaultClassroomId ? { classroomId: defaultClassroomId } : {}),
            startAt: '2026-04-30T10:15:00',
            endAt: '2026-04-30T11:00:00',
            groupId: 'group-1',
          })
        }
      >
        Save one-off schedule
      </button>
      <button onClick={onClose}>Close one-off schedule</button>
    </div>
  ),
}));

function renderTeacherDashboard(props?: React.ComponentProps<typeof TeacherDashboard>) {
  const rendered = renderWithQueryClient(<TeacherDashboard {...props} />);
  queryClient = rendered.queryClient;
  return rendered;
}

async function renderTeacherDashboardReady(props?: React.ComponentProps<typeof TeacherDashboard>) {
  const rendered = renderTeacherDashboard(props);
  await Promise.resolve();
  return rendered;
}

function mockNow(isoString: string) {
  const fixed = new RealDate(isoString);

  type MockDateArgs =
    | []
    | [value: string | number | Date]
    | [year: number, monthIndex: number]
    | [year: number, monthIndex: number, date: number]
    | [year: number, monthIndex: number, date: number, hours: number]
    | [year: number, monthIndex: number, date: number, hours: number, minutes: number]
    | [
        year: number,
        monthIndex: number,
        date: number,
        hours: number,
        minutes: number,
        seconds: number,
      ]
    | [
        year: number,
        monthIndex: number,
        date: number,
        hours: number,
        minutes: number,
        seconds: number,
        ms: number,
      ];

  class MockDate extends RealDate {
    constructor(...args: MockDateArgs) {
      if (args.length === 0) {
        super(fixed.valueOf());
        return;
      }

      if (args.length === 1) {
        super(args[0]);
        return;
      }

      if (args.length === 2) {
        super(args[0], args[1]);
        return;
      }

      if (args.length === 3) {
        super(args[0], args[1], args[2]);
        return;
      }

      if (args.length === 4) {
        super(args[0], args[1], args[2], args[3]);
        return;
      }

      if (args.length === 5) {
        super(args[0], args[1], args[2], args[3], args[4]);
        return;
      }

      if (args.length === 6) {
        super(args[0], args[1], args[2], args[3], args[4], args[5]);
        return;
      }

      super(args[0], args[1], args[2], args[3], args[4], args[5], args[6]);
    }

    static now(): number {
      return fixed.valueOf();
    }

    static parse = RealDate.parse;
    static UTC = RealDate.UTC;
  }

  vi.stubGlobal('Date', MockDate);
}

function makeClassroom(overrides: Partial<MockClassroomListItem> = {}): MockClassroomListItem {
  return {
    id: 'classroom-1',
    name: 'lab-a',
    displayName: 'Lab A',
    defaultGroupId: 'group-1',
    defaultGroupDisplayName: 'Investigacion',
    activeGroupId: null,
    activeGroupUnrestricted: false,
    createdAt: '2026-04-01T00:00:00.000Z',
    updatedAt: '2026-04-01T00:00:00.000Z',
    currentGroupId: 'group-1',
    currentGroupDisplayName: 'Investigacion',
    currentGroupSource: 'schedule',
    machineCount: 12,
    onlineMachineCount: 10,
    status: 'operational',
    captivePortalDomains: [],
    exclusiveAccess: false,
    exclusiveTeacherId: null,
    machines: [],
    ...overrides,
  };
}

function makeWeeklySchedule(
  overrides: Partial<ScheduleWithPermissions> = {}
): ScheduleWithPermissions {
  return {
    id: 'weekly-1',
    classroomId: 'classroom-1',
    dayOfWeek: 3,
    startTime: '09:00',
    endTime: '10:00',
    groupId: 'group-1',
    groupDisplayName: 'Investigacion',
    teacherId: 'teacher-1',
    teacherName: 'Ada',
    recurrence: 'weekly',
    createdAt: '2026-04-01T00:00:00.000Z',
    updatedAt: '2026-04-01T00:00:00.000Z',
    isMine: true,
    canEdit: true,
    ...overrides,
  };
}

function makeOneOffSchedule(
  overrides: Partial<OneOffScheduleWithPermissions> = {}
): OneOffScheduleWithPermissions {
  return {
    id: 'one-off-1',
    classroomId: 'classroom-2',
    startAt: '2026-04-29T12:00:00',
    endAt: '2026-04-29T13:00:00',
    groupId: 'group-2',
    groupDisplayName: 'Examen',
    teacherId: 'teacher-1',
    teacherName: 'Ada',
    recurrence: 'one_off',
    createdAt: '2026-04-01T00:00:00',
    updatedAt: '2026-04-01T00:00:00',
    isMine: true,
    canEdit: true,
    ...overrides,
  };
}

function primeDashboardData(options?: {
  classrooms?: MockClassroomListItem[];
  favoriteClassroomIds?: string[];
  schedulesByClassroom?: Record<
    string,
    {
      schedules: ScheduleWithPermissions[];
      oneOffSchedules: OneOffScheduleWithPermissions[];
    }
  >;
}) {
  mockListFavorites.mockResolvedValue({ classroomIds: options?.favoriteClassroomIds ?? [] });
  const classrooms = options?.classrooms ?? [
    makeClassroom(),
    makeClassroom({
      id: 'classroom-2',
      name: 'lab-b',
      displayName: 'Lab B',
      defaultGroupId: 'group-2',
      defaultGroupDisplayName: 'Examen',
      currentGroupId: 'group-2',
      currentGroupDisplayName: 'Examen',
      machineCount: 14,
      onlineMachineCount: 14,
    }),
  ];

  const schedulesByClassroom = options?.schedulesByClassroom ?? {
    'classroom-1': {
      schedules: [makeWeeklySchedule()],
      oneOffSchedules: [],
    },
    'classroom-2': {
      schedules: [],
      oneOffSchedules: [makeOneOffSchedule()],
    },
  };

  mockClassroomsListQuery.mockResolvedValue(classrooms);
  mockGroupsListQuery.mockResolvedValue([
    {
      id: 'group-1',
      name: 'Investigacion',
      displayName: 'Grupo para proyectos de investigación',
      enabled: true,
    },
    {
      id: 'group-2',
      name: 'Examen',
      displayName: 'Política restringida para exámenes',
      enabled: true,
    },
  ]);
  mockSetActiveGroup.mockResolvedValue({});
  mockSchedulesCreate.mockResolvedValue({});
  mockSchedulesCreateOneOff.mockResolvedValue({});
  mockSchedulesUpdate.mockResolvedValue({});
  mockSchedulesUpdateOneOff.mockResolvedValue({});
  mockSchedulesDelete.mockResolvedValue({});
  const allWeekly = Object.values(schedulesByClassroom).flatMap((entry) => entry.schedules);
  const allOneOff = Object.values(schedulesByClassroom).flatMap((entry) => entry.oneOffSchedules);
  mockListMineQuery.mockResolvedValue({
    schedules: allWeekly,
    oneOffSchedules: allOneOff,
  });
}

afterEach(() => {
  queryClient?.clear();
  queryClient = null;
  vi.unstubAllGlobals();
});

describe('TeacherDashboard', () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mockNow('2026-04-29T09:30:00');
    localStorage.clear();
    primeDashboardData();
  });

  it('renders the daily focus panel before the weekly calendar and shows the current class label', async () => {
    await renderTeacherDashboardReady();
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    await waitFor(() => {
      expect(screen.getByText("Today's schedule")).toBeInTheDocument();
    });
    await waitFor(() => {
      expect(screen.getByText('Current class')).toBeInTheDocument();
    });
    expect(screen.getAllByText('Investigacion - Lab A').length).toBeGreaterThan(0);

    const headings = screen.getAllByRole('heading').map((heading) => heading.textContent);
    expect(headings.indexOf("Today's schedule")).toBeLessThan(headings.indexOf('Week'));
    expect(headings.indexOf('Classroom control')).toBeLessThan(headings.indexOf('Week'));
    expect(headings.indexOf('Classrooms with an active group')).toBeLessThan(
      headings.indexOf('Week')
    );
  });

  it('shows the next class when no entry is active', async () => {
    mockNow('2026-04-29T10:30:00');
    await renderTeacherDashboardReady();
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    expect(await screen.findByText('Next class')).toBeInTheDocument();
    expect(screen.getAllByText('Examen - Lab B').length).toBeGreaterThan(0);
  });

  it('resets the selected week when pressing Today and keeps Today schedule intact across weeks', async () => {
    await renderTeacherDashboardReady();
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    await screen.findByRole('button', { name: 'View details Investigacion - Lab A 09:00-10:00' });

    fireEvent.click(screen.getByRole('button', { name: 'Next week' }));
    await waitFor(() => {
      expect(
        screen.queryByRole('button', { name: 'View details Examen - Lab B 12:00-13:00' })
      ).not.toBeInTheDocument();
    });
    expect(screen.getByText('Current class')).toBeInTheDocument();
    expect(screen.queryByText('No more classes scheduled today.')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Today' }));
    expect(
      await screen.findByRole('button', { name: 'View details Examen - Lab B 12:00-13:00' })
    ).toBeInTheDocument();
  });

  it('navigates directly to the classroom from Today focus and from the schedule detail modal', async () => {
    const onNavigateToClassroom = vi.fn();
    await renderTeacherDashboardReady({ onNavigateToClassroom });
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    const todayGoToClassroom = await screen.findByRole('button', { name: 'Go to classroom' });
    fireEvent.click(todayGoToClassroom);

    expect(onNavigateToClassroom).toHaveBeenCalledWith({ id: 'classroom-1', name: 'Lab A' });
    expect(screen.queryByRole('dialog', { name: 'Schedule details' })).not.toBeInTheDocument();

    fireEvent.click(
      screen.getByRole('button', { name: 'View details Investigacion - Lab A 09:00-10:00' })
    );
    const dialog = await screen.findByRole('dialog', { name: 'Schedule details' });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Go to classroom' }));

    expect(onNavigateToClassroom).toHaveBeenCalledTimes(2);
    expect(onNavigateToClassroom).toHaveBeenLastCalledWith({ id: 'classroom-1', name: 'Lab A' });
    await waitFor(() => {
      expect(screen.queryByRole('dialog', { name: 'Schedule details' })).not.toBeInTheDocument();
    });
  });

  it('shows prior-week entries when pressing previous week', async () => {
    primeDashboardData({
      schedulesByClassroom: {
        'classroom-1': {
          schedules: [
            makeWeeklySchedule({
              dayOfWeek: 3,
              startTime: '08:00',
              endTime: '09:00',
            }),
          ],
          oneOffSchedules: [],
        },
        'classroom-2': {
          schedules: [],
          oneOffSchedules: [
            makeOneOffSchedule({
              startAt: '2026-04-22T12:00:00',
              endAt: '2026-04-22T13:00:00',
            }),
          ],
        },
      },
    });

    await renderTeacherDashboardReady();
    // The calendar shell also renders before classrooms load, so wait for a loaded entry.
    await screen.findByRole('button', { name: 'View details Investigacion - Lab A 08:00-09:00' });
    fireEvent.click(screen.getByRole('button', { name: 'Previous week' }));
    expect(mockListMineQuery).toHaveBeenCalledTimes(1);

    expect(
      await screen.findByRole('button', { name: 'View details Examen - Lab B 12:00-13:00' })
    ).toBeInTheDocument();
  });

  it('opens the detail panel when selecting a calendar block', async () => {
    await renderTeacherDashboardReady();
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    const block = await screen.findByRole('button', {
      name: 'View details Investigacion - Lab A 09:00-10:00',
    });

    fireEvent.click(block);

    const dialog = await screen.findByRole('dialog', { name: 'Schedule details' });
    expect(within(dialog).getByRole('heading', { name: 'Schedule details' })).toBeInTheDocument();
    expect(within(dialog).getByText('Weekly')).toBeInTheDocument();
  });

  it('routes classroom actions from the detail panel and opens the expected edit and delete flows', async () => {
    const onNavigateToRules = vi.fn();
    await renderTeacherDashboardReady({ onNavigateToRules });
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    const block = await screen.findByRole('button', {
      name: 'View details Investigacion - Lab A 09:00-10:00',
    });
    fireEvent.click(block);

    const dialog = await screen.findByRole('dialog', { name: 'Schedule details' });

    fireEvent.click(within(dialog).getByRole('button', { name: 'View rules' }));
    expect(onNavigateToRules).toHaveBeenCalledWith({ id: 'group-1', name: 'Investigacion' });

    fireEvent.click(within(dialog).getByRole('button', { name: 'Take control' }));
    await waitFor(() => {
      expect(mockSetActiveGroup).toHaveBeenCalledWith({ id: 'classroom-1', groupId: 'group-1' });
    });

    fireEvent.click(within(dialog).getByRole('button', { name: 'End class' }));
    await waitFor(() => {
      expect(mockSetActiveGroup).toHaveBeenCalledWith({ id: 'classroom-1', groupId: null });
    });

    fireEvent.click(within(dialog).getByRole('button', { name: 'Edit schedule' }));
    expect(await screen.findByTestId('schedule-form-modal')).toHaveTextContent(
      'Weekly schedule:weekly-1'
    );

    fireEvent.click(screen.getByRole('button', { name: 'Close weekly schedule' }));
    await waitFor(() => {
      expect(screen.queryByTestId('schedule-form-modal')).not.toBeInTheDocument();
    });

    fireEvent.click(
      screen.getByRole('button', {
        name: 'View details Examen - Lab B 12:00-13:00',
      })
    );

    const oneOffDialog = await screen.findByRole('dialog', { name: 'Schedule details' });
    fireEvent.click(within(oneOffDialog).getByRole('button', { name: 'Edit schedule' }));
    expect(await screen.findByTestId('one-off-schedule-form-modal')).toHaveTextContent(
      'One-off schedule:one-off-1'
    );

    fireEvent.click(screen.getByRole('button', { name: 'Close one-off schedule' }));
    await waitFor(() => {
      expect(screen.queryByTestId('one-off-schedule-form-modal')).not.toBeInTheDocument();
    });

    fireEvent.click(
      screen.getByRole('button', {
        name: 'View details Investigacion - Lab A 09:00-10:00',
      })
    );
    const deleteDialog = await screen.findByRole('dialog', { name: 'Schedule details' });
    fireEvent.click(within(deleteDialog).getByRole('button', { name: 'Delete schedule' }));

    const confirmDialog = await screen.findByRole('dialog', { name: 'Delete schedule' });
    expect(confirmDialog).toHaveTextContent('Investigacion - Lab A');
    expect(confirmDialog).toHaveTextContent('Weekly');
    expect(confirmDialog).toHaveTextContent('09:00 - 10:00');
  });

  it('saves edited weekly and one-off schedules and refreshes dashboard data', async () => {
    await renderTeacherDashboardReady();
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    fireEvent.click(
      await screen.findByRole('button', {
        name: 'View details Investigacion - Lab A 09:00-10:00',
      })
    );
    fireEvent.click(
      within(await screen.findByRole('dialog', { name: 'Schedule details' })).getByRole('button', {
        name: 'Edit schedule',
      })
    );
    fireEvent.click(await screen.findByRole('button', { name: 'Save weekly schedule' }));

    await waitFor(() => {
      expect(mockSchedulesUpdate).toHaveBeenCalledWith({
        id: 'weekly-1',
        dayOfWeek: 4,
        startTime: '10:00',
        endTime: '11:00',
        groupId: 'group-2',
      });
    });
    await waitFor(() => {
      expect(screen.queryByTestId('schedule-form-modal')).not.toBeInTheDocument();
    });

    fireEvent.click(
      await screen.findByRole('button', {
        name: 'View details Examen - Lab B 12:00-13:00',
      })
    );
    fireEvent.click(
      within(await screen.findByRole('dialog', { name: 'Schedule details' })).getByRole('button', {
        name: 'Edit schedule',
      })
    );
    fireEvent.click(await screen.findByRole('button', { name: 'Save one-off schedule' }));

    await waitFor(() => {
      expect(mockSchedulesUpdateOneOff).toHaveBeenCalledWith({
        id: 'one-off-1',
        startAt: '2026-04-30T10:15:00',
        endAt: '2026-04-30T11:00:00',
        groupId: 'group-1',
      });
    });
    await waitFor(() => {
      expect(screen.queryByTestId('one-off-schedule-form-modal')).not.toBeInTheDocument();
    });
    expect(mockClassroomsListQuery).toHaveBeenCalledTimes(3);
  });

  it('deletes a selected schedule and closes both detail and confirm dialogs', async () => {
    await renderTeacherDashboardReady();
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    fireEvent.click(
      await screen.findByRole('button', {
        name: 'View details Investigacion - Lab A 09:00-10:00',
      })
    );
    fireEvent.click(
      within(await screen.findByRole('dialog', { name: 'Schedule details' })).getByRole('button', {
        name: 'Delete schedule',
      })
    );
    fireEvent.click(
      within(await screen.findByRole('dialog', { name: 'Delete schedule' })).getByRole('button', {
        name: 'Delete',
      })
    );

    await waitFor(() => {
      expect(mockSchedulesDelete).toHaveBeenCalledWith({ id: 'weekly-1' });
    });
    await waitFor(() => {
      expect(screen.queryByRole('dialog', { name: 'Delete schedule' })).not.toBeInTheDocument();
    });
    expect(screen.queryByRole('dialog', { name: 'Schedule details' })).not.toBeInTheDocument();
  });

  it('shows schedule mutation errors and reports the failed operation', async () => {
    mockSetActiveGroup.mockRejectedValueOnce(new Error('cannot control'));
    await renderTeacherDashboardReady();
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    fireEvent.click(
      await screen.findByRole('button', {
        name: 'View details Investigacion - Lab A 09:00-10:00',
      })
    );
    const dialog = await screen.findByRole('dialog', { name: 'Schedule details' });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Take control' }));

    expect(
      await screen.findByText('Unable to apply the group to the classroom')
    ).toBeInTheDocument();
    expect(mockReportError).toHaveBeenCalledWith(
      'Failed to apply active group:',
      expect.any(Error)
    );

    mockSchedulesUpdate.mockRejectedValueOnce(
      Object.assign(new Error('That time slot is already reserved'), {
        data: { code: 'CONFLICT' },
      })
    );
    fireEvent.click(within(dialog).getByRole('button', { name: 'Edit schedule' }));
    fireEvent.click(await screen.findByRole('button', { name: 'Save weekly schedule' }));

    await waitFor(() => {
      expect(screen.getAllByText('That time slot is already reserved').length).toBeGreaterThan(0);
    });
    expect(mockReportError).toHaveBeenCalledWith('Failed to save schedule:', expect.any(Error));
  });

  it('keeps schedule dialogs open when release, one-off save, or delete attempts fail', async () => {
    mockSetActiveGroup.mockRejectedValueOnce(new Error('cannot release'));
    mockSchedulesUpdateOneOff.mockRejectedValueOnce(
      Object.assign(new Error('one-off conflict'), { data: { code: 'CONFLICT' } })
    );
    mockSchedulesDelete.mockRejectedValueOnce(
      Object.assign(new Error('cannot delete'), { data: { code: 'NOT_FOUND' } })
    );

    await renderTeacherDashboardReady();
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    fireEvent.click(
      await screen.findByRole('button', {
        name: 'View details Investigacion - Lab A 09:00-10:00',
      })
    );
    const weeklyDialog = await screen.findByRole('dialog', { name: 'Schedule details' });

    fireEvent.click(within(weeklyDialog).getByRole('button', { name: 'End class' }));
    expect(
      await screen.findByText('Unable to apply the group to the classroom')
    ).toBeInTheDocument();
    expect(mockReportError).toHaveBeenCalledWith('Failed to release classroom:', expect.any(Error));

    fireEvent.click(
      await screen.findByRole('button', {
        name: 'View details Examen - Lab B 12:00-13:00',
      })
    );
    fireEvent.click(
      within(await screen.findByRole('dialog', { name: 'Schedule details' })).getByRole('button', {
        name: 'Edit schedule',
      })
    );
    fireEvent.click(await screen.findByRole('button', { name: 'Save one-off schedule' }));

    await waitFor(() => {
      expect(mockSchedulesUpdateOneOff).toHaveBeenCalledWith({
        id: 'one-off-1',
        startAt: '2026-04-30T10:15:00',
        endAt: '2026-04-30T11:00:00',
        groupId: 'group-1',
      });
    });
    expect(screen.getByTestId('one-off-schedule-form-modal')).toBeInTheDocument();
    expect(mockReportError).toHaveBeenCalledWith(
      'Failed to save one-off schedule:',
      expect.any(Error)
    );

    fireEvent.click(screen.getByRole('button', { name: 'Close one-off schedule' }));
    fireEvent.click(
      await screen.findByRole('button', {
        name: 'View details Investigacion - Lab A 09:00-10:00',
      })
    );
    fireEvent.click(
      within(await screen.findByRole('dialog', { name: 'Schedule details' })).getByRole('button', {
        name: 'Delete schedule',
      })
    );
    fireEvent.click(
      within(await screen.findByRole('dialog', { name: 'Delete schedule' })).getByRole('button', {
        name: 'Delete',
      })
    );

    await waitFor(() => {
      expect(
        screen.getAllByText('The schedule or the classroom no longer exists. Reload the page.')
          .length
      ).toBeGreaterThan(0);
    });
    expect(screen.queryByText('cannot delete')).not.toBeInTheDocument();
    expect(screen.getByRole('dialog', { name: 'Delete schedule' })).toBeInTheDocument();
    expect(mockReportError).toHaveBeenCalledWith('Failed to delete schedule:', expect.any(Error));
  });

  it('confirms manual control replacement before applying it', async () => {
    const onNavigateToRules = vi.fn();
    primeDashboardData({
      classrooms: [
        makeClassroom({
          activeGroupId: 'group-2',
          currentGroupId: 'group-2',
          currentGroupDisplayName: 'Examen',
          currentGroupSource: 'manual',
        }),
      ],
      schedulesByClassroom: {
        'classroom-1': {
          schedules: [makeWeeklySchedule()],
          oneOffSchedules: [],
        },
      },
    });

    await renderTeacherDashboardReady({ onNavigateToRules });
    const [classroomSelect, groupSelect] = await screen.findAllByRole('combobox');

    fireEvent.change(classroomSelect, { target: { value: 'classroom-1' } });
    fireEvent.change(groupSelect, { target: { value: 'group-1' } });
    fireEvent.click(screen.getByRole('button', { name: 'Manage rules for this group' }));
    expect(onNavigateToRules).toHaveBeenCalledWith({ id: 'group-1', name: 'Investigacion' });

    fireEvent.click(screen.getByRole('button', { name: 'Apply group' }));

    const confirmDialog = await screen.findByRole('dialog', { name: 'Confirm change' });
    expect(confirmDialog).toHaveTextContent('Examen');
    expect(confirmDialog).toHaveTextContent('Investigacion');
    expect(mockSetActiveGroup).not.toHaveBeenCalled();

    fireEvent.click(within(confirmDialog).getByRole('button', { name: 'Replace' }));

    await waitFor(() => {
      expect(mockSetActiveGroup).toHaveBeenCalledWith({ id: 'classroom-1', groupId: 'group-1' });
    });
  });

  it('lists favorite classrooms first in the control classroom selector', async () => {
    primeDashboardData({ favoriteClassroomIds: ['classroom-2'] });

    await renderTeacherDashboardReady();
    const [classroomSelect] = await screen.findAllByRole('combobox');

    await waitFor(() => {
      expect(within(classroomSelect).getByRole('group', { name: 'Favorites' })).toHaveTextContent(
        'Lab B'
      );
    });
    expect(
      within(classroomSelect).getByRole('group', { name: 'Other classrooms' })
    ).toHaveTextContent('Lab A');
  });

  it('applies free browsing as an unrestricted manual override', async () => {
    await renderTeacherDashboardReady();
    const [classroomSelect, groupSelect] = await screen.findAllByRole('combobox');

    fireEvent.change(classroomSelect, { target: { value: 'classroom-1' } });
    fireEvent.change(groupSelect, { target: { value: '__free_browsing__' } });
    fireEvent.click(screen.getByRole('button', { name: 'Apply group' }));

    await waitFor(() => {
      expect(mockSetActiveGroup).toHaveBeenCalledWith({
        id: 'classroom-1',
        groupId: null,
        unrestricted: true,
      });
    });
  });

  it('closes the manual replacement dialog without applying the change', async () => {
    primeDashboardData({
      classrooms: [
        makeClassroom({
          activeGroupId: 'group-2',
          currentGroupId: 'group-2',
          currentGroupDisplayName: 'Examen',
          currentGroupSource: 'manual',
        }),
      ],
      schedulesByClassroom: {
        'classroom-1': {
          schedules: [makeWeeklySchedule()],
          oneOffSchedules: [],
        },
      },
    });

    await renderTeacherDashboardReady();
    const [classroomSelect, groupSelect] = await screen.findAllByRole('combobox');

    fireEvent.change(classroomSelect, { target: { value: 'classroom-1' } });
    fireEvent.change(groupSelect, { target: { value: 'group-1' } });
    fireEvent.click(screen.getByRole('button', { name: 'Apply group' }));

    const confirmDialog = await screen.findByRole('dialog', { name: 'Confirm change' });
    fireEvent.click(within(confirmDialog).getByRole('button', { name: 'Cancel' }));

    await waitFor(() => {
      expect(screen.queryByRole('dialog', { name: 'Confirm change' })).not.toBeInTheDocument();
    });
    expect(mockSetActiveGroup).not.toHaveBeenCalled();
  });

  it('shows and closes a one-off delete confirmation', async () => {
    await renderTeacherDashboardReady();
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    fireEvent.click(
      await screen.findByRole('button', {
        name: 'View details Examen - Lab B 12:00-13:00',
      })
    );
    fireEvent.click(
      within(await screen.findByRole('dialog', { name: 'Schedule details' })).getByRole('button', {
        name: 'Delete schedule',
      })
    );

    const confirmDialog = await screen.findByRole('dialog', { name: 'Delete schedule' });
    expect(confirmDialog).toHaveTextContent('Type: One-off');

    fireEvent.click(within(confirmDialog).getByRole('button', { name: 'Cancel' }));

    await waitFor(() => {
      expect(screen.queryByRole('dialog', { name: 'Delete schedule' })).not.toBeInTheDocument();
    });
    expect(mockSchedulesDelete).not.toHaveBeenCalled();
  });

  it('keeps free browsing available for teachers without policies', async () => {
    mockGroupsListQuery.mockResolvedValue([]);
    await renderTeacherDashboardReady();

    expect(
      await screen.findByText('You have no groups. Free browsing is still available.')
    ).toBeInTheDocument();
    expect(screen.getByRole('option', { name: 'Free browsing (no group)' })).toBeInTheDocument();
  });

  it('guides teachers without groups or schedules and books a schedule from the card', async () => {
    mockGroupsListQuery.mockResolvedValue([]);
    mockListMineQuery.mockResolvedValue({ schedules: [], oneOffSchedules: [] });
    const onNavigateToGroups = vi.fn();
    const onNavigateToClassroom = vi.fn();
    await renderTeacherDashboardReady({ onNavigateToGroups, onNavigateToClassroom });

    const card = within(await screen.findByTestId('teacher-getting-started'));
    fireEvent.click(card.getByRole('button', { name: 'Go to groups' }));
    expect(onNavigateToGroups).toHaveBeenCalledTimes(1);
    fireEvent.click(card.getByRole('button', { name: 'Go to classrooms' }));
    expect(onNavigateToClassroom).toHaveBeenCalledWith({ id: 'classroom-1', name: 'Lab A' });

    fireEvent.click(card.getByRole('button', { name: 'Book a weekly schedule' }));
    expect(await screen.findByTestId('schedule-form-modal')).toBeInTheDocument();
  });

  it('does not show the getting started card once there are groups and schedules', async () => {
    await renderTeacherDashboardReady();

    expect(await screen.findByText('Current class')).toBeInTheDocument();
    await screen.findByRole('button', { name: 'View details Investigacion - Lab A 09:00-10:00' });
    expect(screen.queryByTestId('teacher-getting-started')).not.toBeInTheDocument();
  });

  it('does not show the getting started card when schedules fail to load', async () => {
    mockListMineQuery.mockRejectedValue(new Error('boom'));
    await renderTeacherDashboardReady();

    expect((await screen.findAllByText('Unable to load your schedules')).length).toBeGreaterThan(0);
    expect(screen.queryByTestId('teacher-getting-started')).not.toBeInTheDocument();
  });

  it('shows retry UI when classroom loading fails and triggers a refetch', async () => {
    mockClassroomsListQuery.mockRejectedValueOnce(new Error('boom'));
    mockClassroomsListQuery.mockResolvedValueOnce([]);

    await renderTeacherDashboardReady();

    expect(await screen.findByText('Unable to load classrooms')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Retry' }));

    await waitFor(() => {
      expect(mockClassroomsListQuery).toHaveBeenCalledTimes(2);
    });
    expect(mockReportError).toHaveBeenCalledWith('Failed to fetch classrooms:', expect.any(Error));
  });

  it('books weekly and one-off schedules directly from the teacher calendar', async () => {
    await renderTeacherDashboardReady();
    fireEvent.click(await screen.findByRole('button', { name: 'Weekly' }));
    expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    expect(await screen.findByTestId('schedule-form-modal')).toHaveTextContent(
      'Weekly schedule:nuevo'
    );
    fireEvent.click(screen.getByRole('button', { name: 'Save weekly schedule' }));

    await waitFor(() => {
      expect(mockSchedulesCreate).toHaveBeenCalledWith({
        classroomId: 'classroom-1',
        dayOfWeek: 4,
        startTime: '10:00',
        endTime: '11:00',
        groupId: 'group-2',
      });
    });

    fireEvent.click(screen.getByRole('button', { name: 'One-off' }));
    expect(await screen.findByTestId('one-off-schedule-form-modal')).toHaveTextContent(
      'One-off schedule:nuevo'
    );
    fireEvent.click(screen.getByRole('button', { name: 'Save one-off schedule' }));

    await waitFor(() => {
      expect(mockSchedulesCreateOneOff).toHaveBeenCalledWith({
        classroomId: 'classroom-1',
        startAt: '2026-04-30T10:15:00',
        endAt: '2026-04-30T11:00:00',
        groupId: 'group-1',
      });
    });
  });

  it('routes Apply my group from Today focus through the replacement confirmation dialog and shows release errors', async () => {
    primeDashboardData({
      classrooms: [
        makeClassroom({
          activeGroupId: 'group-2',
          currentGroupId: 'group-2',
          currentGroupDisplayName: 'Examen',
          currentGroupSource: 'manual',
        }),
      ],
      schedulesByClassroom: {
        'classroom-1': {
          schedules: [makeWeeklySchedule()],
          oneOffSchedules: [],
        },
      },
    });

    await renderTeacherDashboardReady();
    await waitFor(() => {
      expect(mockListMineQuery).toHaveBeenCalledTimes(1);
    });

    fireEvent.click(await screen.findByRole('button', { name: 'Apply my group' }));
    const confirmDialog = await screen.findByRole('dialog', { name: 'Confirm change' });
    expect(confirmDialog).toHaveTextContent('Examen');
    fireEvent.click(within(confirmDialog).getByRole('button', { name: 'Cancel' }));
    expect(mockSetActiveGroup).not.toHaveBeenCalled();

    mockSetActiveGroup.mockRejectedValueOnce(new Error('network fail'));
    const activeClassroomsCard = screen.getByRole('heading', {
      name: 'Classrooms with an active group',
    }).parentElement;
    if (!activeClassroomsCard) throw new Error('Active classrooms card not found');
    fireEvent.click(within(activeClassroomsCard).getByRole('button', { name: 'End class' }));
    expect(await within(activeClassroomsCard).findByRole('alert')).toHaveTextContent(
      'Unable to end the class. Try again.'
    );
  });
});
