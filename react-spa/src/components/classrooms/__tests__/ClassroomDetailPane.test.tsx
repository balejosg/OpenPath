import type React from 'react';
import { fireEvent, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import type {
  Classroom,
  OneOffScheduleWithPermissions,
  ScheduleWithPermissions,
} from '../../../types';
import ClassroomDetailPane from '../ClassroomDetailPane';

vi.mock('../../WeeklyCalendar', () => ({
  default: ({ onAddClick }: { onAddClick: (dayOfWeek: number, startTime: string) => void }) => (
    <button data-testid="weekly-calendar" onClick={() => onAddClick(2, '10:00')}>
      weekly-calendar
    </button>
  ),
}));

function buildClassroom(overrides: Partial<Classroom> = {}): Classroom {
  return {
    id: 'classroom-1',
    name: 'Aula 1',
    displayName: 'Aula 1',
    defaultGroupId: 'group-default',
    computerCount: 2,
    activeGroup: null,
    currentGroupId: 'group-default',
    currentGroupSource: 'default',
    status: 'operational',
    onlineMachineCount: 1,
    machines: [
      {
        id: 'machine-1',
        hostname: 'pc-01',
        lastSeen: '2026-03-06T08:00:00.000Z',
        status: 'online',
      },
      {
        id: 'machine-2',
        hostname: 'pc-02',
        lastSeen: null,
        status: 'offline',
      },
    ],
    ...overrides,
  };
}

function buildWeeklySchedule(
  overrides: Partial<ScheduleWithPermissions> = {}
): ScheduleWithPermissions {
  return {
    id: 'schedule-1',
    classroomId: 'classroom-1',
    dayOfWeek: 2,
    startTime: '10:00',
    endTime: '11:00',
    groupId: 'group-default',
    teacherId: 'teacher-1',
    recurrence: 'weekly',
    createdAt: '2026-03-06T08:00:00.000Z',
    isMine: true,
    canEdit: true,
    ...overrides,
  };
}

function buildOneOffSchedule(
  overrides: Partial<OneOffScheduleWithPermissions> = {}
): OneOffScheduleWithPermissions {
  return {
    id: 'one-off-1',
    classroomId: 'classroom-1',
    startAt: '2026-03-06T10:00:00.000Z',
    endAt: '2026-03-06T11:00:00.000Z',
    groupId: 'group-default',
    teacherId: 'teacher-1',
    recurrence: 'one_off',
    createdAt: '2026-03-06T08:00:00.000Z',
    isMine: true,
    canEdit: true,
    ...overrides,
  };
}

function buildProps(overrides: Partial<React.ComponentProps<typeof ClassroomDetailPane>> = {}) {
  return {
    admin: true,
    allowedGroups: [
      { id: 'group-default', name: 'default', displayName: 'Grupo Default', enabled: true },
      { id: 'group-alt', name: 'alt', displayName: 'Grupo Alterno', enabled: true },
    ],
    calendarGroupsForDisplay: [{ id: 'group-default', displayName: 'Grupo Default' }],
    classroomConfigError: '',
    activeGroupSelectValue: '',
    defaultGroupSelectValue: 'group-default',
    selectedClassroom: buildClassroom(),
    selectedClassroomSource: 'default' as const,
    groupById: new Map([
      ['group-default', { id: 'group-default', name: 'default', displayName: 'Grupo Default' }],
      ['group-alt', { id: 'group-alt', name: 'alt', displayName: 'Grupo Alterno' }],
    ]),
    schedules: [buildWeeklySchedule()],
    sortedOneOffSchedules: [buildOneOffSchedule()],
    loadingSchedules: false,
    scheduleError: '',
    activeSchedule: buildWeeklySchedule(),
    exemptionByMachineId: new Map([
      [
        'machine-1',
        {
          id: 'exemption-1',
          machineId: 'machine-1',
          machineHostname: 'pc-01',
          classroomId: 'classroom-1',
          scheduleId: 'schedule-1',
          groupId: null,
          source: 'schedule' as const,
          reason: null,
          createdBy: 'teacher-1',
          createdAt: '2026-03-06T08:00:00.000Z',
          expiresAt: '2026-03-06T11:00:00.000Z',
        },
      ],
    ]),
    exemptionMutating: {},
    exemptionsError: null,
    loadingExemptions: false,
    enrollModalLoadingToken: false,
    onOpenNewModal: vi.fn(),
    onOpenDeleteDialog: vi.fn(),
    onRequestActiveGroupChange: vi.fn(),
    onDefaultGroupChange: vi.fn(),
    onCaptivePortalDomainsChange: vi.fn(),
    onOpenEnrollModal: vi.fn(),
    onCreateExemption: vi.fn(),
    onCreateOperationalExemption: vi.fn(),
    onDeleteExemption: vi.fn(),
    onRequestDecommission: vi.fn(),
    onCancelDecommission: vi.fn(),
    onForgetMachine: vi.fn(),
    removalMutating: false,
    onOpenScheduleCreate: vi.fn(),
    onOpenScheduleEdit: vi.fn(),
    onRequestScheduleDelete: vi.fn(),
    onOpenOneOffScheduleCreate: vi.fn(),
    onOpenOneOffScheduleEdit: vi.fn(),
    onRequestOneOffScheduleDelete: vi.fn(),
    ...overrides,
  };
}

describe('ClassroomDetailPane', () => {
  it('forwards the host delete capability to the settings card', () => {
    const props = buildProps({ admin: false, canDeleteClassroom: true });
    render(<ClassroomDetailPane {...props} />);

    expect(screen.getByRole('button', { name: /Delete classroom/i })).toBeInTheDocument();
  });

  it('shows the empty admin state and opens the create modal', () => {
    const props = buildProps({ selectedClassroom: null });
    render(<ClassroomDetailPane {...props} />);

    expect(screen.getByTestId('classrooms-empty-state')).toBeInTheDocument();
    expect(screen.queryByRole('tablist')).not.toBeInTheDocument();
    expect(screen.getByText('No classrooms')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: /create classroom/i }));

    expect(props.onOpenNewModal).toHaveBeenCalledTimes(1);
  });

  it('hides the create CTA in the empty non-admin state', () => {
    render(<ClassroomDetailPane {...buildProps({ admin: false, selectedClassroom: null })} />);

    expect(screen.getByText('No classrooms')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: /create classroom/i })).not.toBeInTheDocument();
  });

  it('renders classroom actions, machine exemptions, and one-off schedule actions', () => {
    const props = buildProps();
    render(<ClassroomDetailPane {...props} />);

    expect(screen.getByText('Classroom settings and status')).toBeInTheDocument();
    expect(screen.getByText('1 of 2 computers online')).toBeInTheDocument();
    expect(screen.getByText(/currently using/i)).toBeInTheDocument();
    expect(
      screen.getByText((_, node) => node?.textContent === 'Currently using default by default')
    ).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: /Delete classroom/i }));
    fireEvent.click(screen.getByRole('tab', { name: /computers|equipos/i }));
    expect(screen.getAllByText(/no restriction/)[0]).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: /install computers/i }));
    fireEvent.click(screen.getByRole('button', { name: 'Restrict' }));
    fireEvent.click(screen.getByRole('button', { name: 'Exempt' }));
    fireEvent.click(screen.getByRole('button', { name: 'Custom' }));
    fireEvent.change(screen.getByLabelText('Hours'), { target: { value: '2' } });
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'Mantenimiento' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create exemption' }));
    fireEvent.click(screen.getByRole('tab', { name: /schedule|horarios/i }));
    fireEvent.click(screen.getAllByRole('button', { name: 'Edit' })[0]);
    fireEvent.click(screen.getAllByRole('button', { name: 'Delete' })[0]);

    expect(props.onOpenDeleteDialog).toHaveBeenCalledTimes(1);
    expect(props.onOpenEnrollModal).toHaveBeenCalledTimes(1);
    expect(props.onDeleteExemption).toHaveBeenCalledWith('machine-1');
    expect(props.onCreateOperationalExemption).toHaveBeenCalledWith(
      'machine-2',
      2,
      'Mantenimiento',
      null
    );
    expect(props.onOpenOneOffScheduleEdit).toHaveBeenCalledWith(props.sortedOneOffSchedules[0]);
    expect(props.onRequestOneOffScheduleDelete).toHaveBeenCalledWith(
      props.sortedOneOffSchedules[0]
    );
  });

  it('renders loading and error states for schedules and classroom config', () => {
    render(
      <ClassroomDetailPane
        {...buildProps({
          selectedClassroom: buildClassroom({ status: 'degraded' }),
          classroomConfigError: 'You cannot leave the classroom without a default group.',
          loadingSchedules: true,
          scheduleError: 'Unable to load schedules',
        })}
      />
    );

    expect(screen.getByText('1 of 2 computers online')).toBeInTheDocument();
    expect(
      screen.getByText('You cannot leave the classroom without a default group.')
    ).toBeInTheDocument();
    fireEvent.click(screen.getByRole('tab', { name: /schedule|horarios/i }));
    expect(screen.getByText('Loading schedules...')).toBeInTheDocument();
  });

  it('renders offline and empty-machine states without release controls', () => {
    render(
      <ClassroomDetailPane
        {...buildProps({
          selectedClassroom: buildClassroom({
            status: 'offline',
            computerCount: 0,
            onlineMachineCount: 0,
            machines: [],
          }),
          sortedOneOffSchedules: [],
          activeSchedule: null,
        })}
      />
    );

    expect(screen.getByText('No computers installed')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('tab', { name: /computers|equipos/i }));
    expect(screen.getByText('No active computers')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('tab', { name: /schedule|horarios/i }));
    expect(screen.getByText('No one-off assignments.')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Release' })).not.toBeInTheDocument();
  });

  it('forwards calendar add actions from the extracted weekly calendar section', () => {
    const props = buildProps();
    render(<ClassroomDetailPane {...props} />);

    fireEvent.click(screen.getByRole('tab', { name: /schedule|horarios/i }));
    fireEvent.click(screen.getByTestId('weekly-calendar'));

    expect(props.onOpenScheduleCreate).toHaveBeenCalledWith(2, '10:00');
  });

  it('switches tabs with click and keeps inactive panels hidden on the panel sections', () => {
    render(<ClassroomDetailPane {...buildProps()} />);

    const settingsTab = screen.getByRole('tab', { name: /settings|ajustes/i });
    const machinesTab = screen.getByRole('tab', { name: /computers|equipos/i });
    const scheduleTab = screen.getByRole('tab', { name: /schedule|horarios/i });

    expect(screen.getByRole('tablist', { name: /classroom detail sections/i })).toBeInTheDocument();
    expect(settingsTab).toHaveAttribute('aria-selected', 'true');
    expect(machinesTab).toHaveAttribute('aria-selected', 'false');

    fireEvent.click(machinesTab);

    expect(settingsTab).toHaveAttribute('aria-selected', 'false');
    expect(machinesTab).toHaveAttribute('aria-selected', 'true');
    expect(document.getElementById('classroom-detail-panel-settings')).toHaveAttribute('hidden');
    expect(document.getElementById('classroom-detail-panel-machines')).not.toHaveAttribute(
      'hidden'
    );

    fireEvent.click(scheduleTab);

    expect(scheduleTab).toHaveAttribute('aria-selected', 'true');
    expect(document.getElementById('classroom-detail-panel-machines')).toHaveAttribute('hidden');
    expect(document.getElementById('classroom-detail-panel-schedule')).not.toHaveAttribute(
      'hidden'
    );
  });

  it('changes and focuses classroom tabs with arrow keys', async () => {
    const user = userEvent.setup();
    render(<ClassroomDetailPane {...buildProps()} />);

    const settingsTab = screen.getByRole('tab', { name: /settings|ajustes/i });
    settingsTab.focus();

    await user.keyboard('{ArrowRight}');
    const machinesTab = screen.getByRole('tab', { name: /computers|equipos/i });
    expect(machinesTab).toHaveAttribute('aria-selected', 'true');
    expect(machinesTab).toHaveFocus();

    await user.keyboard('{ArrowLeft}');
    expect(settingsTab).toHaveAttribute('aria-selected', 'true');
    expect(settingsTab).toHaveFocus();
  });

  it('persists the active tab when selected classroom changes and resets after no selection', () => {
    const { rerender } = render(<ClassroomDetailPane {...buildProps()} />);

    fireEvent.click(screen.getByRole('tab', { name: /schedule|horarios/i }));
    expect(screen.getByRole('tab', { name: /schedule|horarios/i })).toHaveAttribute(
      'aria-selected',
      'true'
    );

    rerender(
      <ClassroomDetailPane
        {...buildProps({
          selectedClassroom: buildClassroom({ id: 'classroom-2', name: 'Aula 2' }),
        })}
      />
    );

    expect(screen.getByRole('tab', { name: /schedule|horarios/i })).toHaveAttribute(
      'aria-selected',
      'true'
    );

    rerender(<ClassroomDetailPane {...buildProps({ selectedClassroom: null })} />);
    rerender(<ClassroomDetailPane {...buildProps()} />);

    expect(screen.getByRole('tab', { name: /settings|ajustes/i })).toHaveAttribute(
      'aria-selected',
      'true'
    );
  });

  it('shows the classroom applications card in its own Applications tab', () => {
    render(
      <ClassroomDetailPane
        {...buildProps({
          classroomAppsCard: <div data-testid="apps-card-stub">apps</div>,
          classroomAppsPendingCount: 3,
        })}
      />
    );

    const appsTab = screen.getByRole('tab', { name: /applications|aplicaciones/i });
    expect(appsTab).toHaveTextContent('3');
    const appsPanel = document.getElementById('classroom-detail-panel-apps');
    expect(appsPanel).toHaveAttribute('hidden');
    expect(appsPanel).toContainElement(screen.getByTestId('apps-card-stub'));
    expect(document.getElementById('classroom-detail-panel-settings')).not.toContainElement(
      screen.getByTestId('apps-card-stub')
    );

    fireEvent.click(appsTab);

    expect(appsTab).toHaveAttribute('aria-selected', 'true');
    expect(appsPanel).not.toHaveAttribute('hidden');
  });

  it('hides the Applications tab when the host provides no applications card', () => {
    render(<ClassroomDetailPane {...buildProps()} />);

    expect(
      screen.queryByRole('tab', { name: /applications|aplicaciones/i })
    ).not.toBeInTheDocument();
    expect(document.getElementById('classroom-detail-panel-apps')).toBeNull();
  });

  it('opens the requested tab for every new request object', () => {
    const card = <div data-testid="apps-card-stub">apps</div>;
    const { rerender } = render(
      <ClassroomDetailPane
        {...buildProps({ classroomAppsCard: card, requestedTab: { tab: 'apps' } })}
      />
    );
    const appsTab = screen.getByRole('tab', { name: /applications|aplicaciones/i });
    expect(appsTab).toHaveAttribute('aria-selected', 'true');

    fireEvent.click(screen.getByRole('tab', { name: /settings|ajustes/i }));
    expect(appsTab).toHaveAttribute('aria-selected', 'false');

    rerender(
      <ClassroomDetailPane
        {...buildProps({ classroomAppsCard: card, requestedTab: { tab: 'apps' } })}
      />
    );
    expect(appsTab).toHaveAttribute('aria-selected', 'true');
  });

  it('notifies the host when a requested tab is applied', () => {
    const card = <div data-testid="apps-card-stub">apps</div>;
    const onRequestedTabApplied = vi.fn();
    const requestedTab = { tab: 'apps' as const };
    render(
      <ClassroomDetailPane
        {...buildProps({
          classroomAppsCard: card,
          requestedTab,
          onRequestedTabApplied,
        })}
      />
    );

    expect(onRequestedTabApplied).toHaveBeenCalledTimes(1);
    expect(onRequestedTabApplied).toHaveBeenCalledWith(requestedTab);
  });

  it('reports tab changes from clicks and requests but not the initial tab', () => {
    const onActiveTabChange = vi.fn();
    const { rerender } = render(<ClassroomDetailPane {...buildProps({ onActiveTabChange })} />);
    expect(onActiveTabChange).not.toHaveBeenCalled();

    fireEvent.click(screen.getByRole('tab', { name: /computers|machines|equipos/i }));
    expect(onActiveTabChange).toHaveBeenLastCalledWith('machines');

    rerender(
      <ClassroomDetailPane
        {...buildProps({ onActiveTabChange, requestedTab: { tab: 'schedule' } })}
      />
    );
    expect(onActiveTabChange).toHaveBeenLastCalledWith('schedule');
    expect(onActiveTabChange).toHaveBeenCalledTimes(2);
  });
});
