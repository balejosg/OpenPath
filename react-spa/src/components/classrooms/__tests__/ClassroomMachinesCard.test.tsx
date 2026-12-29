import type React from 'react';
import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import type { Classroom, ClassroomExemption, MachineHealth } from '../../../types';

vi.mock('../../../lib/auth', () => ({
  isAdmin: () => true,
  getCurrentUser: () => ({ id: 'admin-1' }),
}));

vi.mock('../../../lib/trpc', () => ({
  trpc: {
    enrollmentPin: {
      getActivePin: {
        query: vi.fn(() =>
          Promise.resolve({
            active: false,
            pin: null,
            expiresAt: null,
            useCount: 0,
          })
        ),
      },
      generatePin: { mutate: vi.fn() },
      revokePin: { mutate: vi.fn() },
    },
  },
}));

import ClassroomMachinesCard from '../ClassroomMachinesCard';

function buildClassroom(overrides: Partial<Classroom> = {}): Classroom {
  return {
    id: 'classroom-1',
    name: 'Aula 1',
    displayName: 'Aula 1',
    defaultGroupId: 'group-default',
    computerCount: 2,
    activeGroup: null,
    currentGroupId: 'group-default',
    currentGroupDisplayName: 'Grupo Default',
    currentGroupSource: 'default',
    status: 'operational',
    onlineMachineCount: 1,
    machines: [
      {
        id: 'machine-1',
        hostname: 'pc-01--0a1b2c3d4e5f',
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

function buildExemption(): ClassroomExemption {
  return {
    id: 'exemption-1',
    machineId: 'machine-1',
    machineHostname: 'pc-01',
    classroomId: 'classroom-1',
    scheduleId: 'schedule-1',
    groupId: null,
    source: 'schedule',
    reason: null,
    createdBy: 'teacher-1',
    createdAt: '2026-03-06T08:00:00.000Z',
    expiresAt: '2026-03-06T11:00:00.000Z',
  };
}

function buildProps(overrides: Partial<React.ComponentProps<typeof ClassroomMachinesCard>> = {}) {
  return {
    admin: true,
    classroom: buildClassroom(),
    groups: [] as React.ComponentProps<typeof ClassroomMachinesCard>['groups'],
    hasActiveSchedule: true,
    exemptionByMachineId: new Map([['machine-1', buildExemption()]]),
    exemptionMutating: {},
    exemptionsError: null,
    loadingExemptions: false,
    enrollModalLoadingToken: false,
    onOpenEnrollModal: vi.fn(),
    onCreateExemption: vi.fn() as React.ComponentProps<
      typeof ClassroomMachinesCard
    >['onCreateExemption'],
    onCreateOperationalExemption: vi.fn(),
    onDeleteExemption: vi.fn(),
    onRequestDecommission: vi.fn(),
    onCancelDecommission: vi.fn(),
    onForgetMachine: vi.fn(),
    removalMutating: false,
    ...overrides,
  };
}

function openRowMenu(hostname: string) {
  fireEvent.click(screen.getByRole('button', { name: `More actions for ${hostname}` }));
}

describe('ClassroomMachinesCard', () => {
  it('opens the exemption form as an accessible dialog that Escape closes', () => {
    render(<ClassroomMachinesCard {...buildProps()} />);
    fireEvent.click(screen.getByRole('button', { name: 'Exempt' }));

    expect(screen.getByRole('dialog', { name: 'Exempt computer' })).toHaveAttribute(
      'aria-modal',
      'true'
    );

    fireEvent.keyDown(window, { key: 'Escape' });
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Exempt' }));
    fireEvent.click(screen.getByRole('button', { name: 'Close' }));
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
  });

  it('shows the hours field only for a custom duration', () => {
    render(<ClassroomMachinesCard {...buildProps()} />);
    fireEvent.click(screen.getByRole('button', { name: 'Exempt' }));
    expect(screen.queryByLabelText('Hours')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Custom' }));
    expect(screen.getByRole('button', { name: 'Custom' })).toHaveAttribute('aria-pressed', 'true');
    expect(screen.getByLabelText('Hours')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: /15 min/i }));
    expect(screen.queryByLabelText('Hours')).not.toBeInTheDocument();
  });

  it('renders exemptions and forwards machine actions', () => {
    const props = buildProps();
    render(<ClassroomMachinesCard {...props} />);

    expect(screen.getByText(/no restriction/)).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: /install computers/i }));
    fireEvent.click(screen.getByRole('button', { name: 'Restrict' }));
    fireEvent.click(screen.getByRole('button', { name: 'Exempt' }));

    expect(props.onOpenEnrollModal).toHaveBeenCalledTimes(1);
    expect(props.onDeleteExemption).toHaveBeenCalledWith('machine-1');
    fireEvent.click(screen.getByRole('button', { name: 'Custom' }));
    fireEvent.change(screen.getByLabelText('Hours'), { target: { value: '3' } });
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'Mantenimiento' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create exemption' }));
    expect(props.onCreateOperationalExemption).toHaveBeenCalledWith(
      'machine-2',
      3,
      'Mantenimiento',
      null
    );
  });

  it('groups exemption group options by ownership for admins', () => {
    render(
      <ClassroomMachinesCard
        {...buildProps({
          groups: [
            { id: 'own-1', name: 'Own group', ownerUserId: 'admin-1', enabled: true },
            { id: 'other-1', name: 'Other group', ownerUserId: 'teacher-2', enabled: true },
          ],
        })}
      />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Exempt' }));

    const select = screen.getByLabelText('Group');
    const optgroups = Array.from(select.querySelectorAll('optgroup'));
    expect(optgroups.map((group) => group.getAttribute('label'))).toEqual([
      'My groups',
      'Other groups',
    ]);
  });

  it('renders the classroom PIN bar only for admins', () => {
    const adminView = render(
      <ClassroomMachinesCard
        {...buildProps({
          admin: true,
          enrollmentPinPanel: <div data-testid="custom-pin-bar">PIN A7K9-3M2P</div>,
        })}
      />
    );
    expect(screen.getByTestId('custom-pin-bar')).toBeInTheDocument();
    adminView.unmount();

    render(
      <ClassroomMachinesCard
        {...buildProps({
          admin: false,
          enrollmentPinPanel: <div data-testid="custom-pin-bar">PIN A7K9-3M2P</div>,
        })}
      />
    );
    expect(screen.queryByTestId('custom-pin-bar')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: /install computers/i })).not.toBeInTheDocument();
  });

  it('renders empty and teacher no-active-schedule states without release controls', () => {
    render(
      <ClassroomMachinesCard
        {...buildProps({
          admin: false,
          classroom: buildClassroom({
            computerCount: 0,
            onlineMachineCount: 0,
            machines: [],
          }),
          hasActiveSchedule: false,
        })}
      />
    );

    expect(screen.getByText('No active computers')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Release' })).not.toBeInTheDocument();
  });

  it('gives teachers schedule apply-group controls during a class and timed exemptions otherwise', () => {
    const props = buildProps({
      admin: false,
      classroom: buildClassroom({ currentGroupSource: 'manual' }),
      exemptionByMachineId: new Map(),
      hasActiveSchedule: true,
    });
    const { rerender } = render(<ClassroomMachinesCard {...props} />);

    // Outside schedule control the teacher gets the timed exemption dialog.
    expect(screen.queryByRole('button', { name: /apply group/i })).not.toBeInTheDocument();
    expect(screen.getAllByRole('button', { name: 'Exempt' })).toHaveLength(2);

    rerender(
      <ClassroomMachinesCard
        {...props}
        classroom={buildClassroom({ currentGroupSource: 'schedule' })}
      />
    );

    // During a scheduled class the release lasts until the slot ends.
    const enabledButtons = screen.getAllByRole('button', { name: /apply group/i });
    expect(enabledButtons).toHaveLength(2);
    expect(enabledButtons[0]).not.toBeDisabled();
    expect(screen.queryByRole('button', { name: 'Exempt' })).not.toBeInTheDocument();
  });

  it('lets a teacher without an active schedule create a timed exemption with a group', () => {
    const onCreateOperationalExemption = vi.fn();
    render(
      <ClassroomMachinesCard
        {...buildProps({
          admin: false,
          classroom: buildClassroom({ currentGroupSource: 'default' }),
          exemptionByMachineId: new Map(),
          hasActiveSchedule: false,
          groups: [
            { id: 'group-x', name: 'Group X', enabled: true },
            { id: 'group-off', name: 'Group Off', enabled: false },
          ],
          onCreateOperationalExemption,
        })}
      />
    );

    expect(screen.queryByRole('button', { name: /install computers/i })).not.toBeInTheDocument();
    fireEvent.click(screen.getAllByRole('button', { name: 'Exempt' })[0]);
    const groupSelect = screen.getByLabelText('Group');
    expect(screen.queryByRole('option', { name: 'Group Off' })).not.toBeInTheDocument();
    fireEvent.change(groupSelect, { target: { value: 'group-x' } });
    fireEvent.click(screen.getByRole('button', { name: 'Custom' }));
    fireEvent.change(screen.getByLabelText('Hours'), { target: { value: '2' } });
    fireEvent.change(screen.getByLabelText('Reason'), { target: { value: 'Examen' } });
    fireEvent.click(screen.getByRole('button', { name: 'Create exemption' }));

    expect(onCreateOperationalExemption).toHaveBeenCalledWith('machine-1', 2, 'Examen', 'group-x');
  });

  it('applies the selected group to a machine', () => {
    const onCreateExemption = vi.fn() as React.ComponentProps<
      typeof ClassroomMachinesCard
    >['onCreateExemption'];
    render(
      <ClassroomMachinesCard
        {...buildProps({
          admin: false,
          classroom: buildClassroom({ currentGroupSource: 'schedule' }),
          exemptionByMachineId: new Map(),
          hasActiveSchedule: true,
          groups: [{ id: 'group-x', name: 'Group X', enabled: true }],
          onCreateExemption,
        })}
      />
    );

    const [select] = screen.getAllByLabelText(/apply group|aplicar grupo/i);
    expect(select).toHaveClass('rounded-lg', 'border');
    fireEvent.change(select, { target: { value: 'group-x' } });
    const [applyButton] = screen.getAllByRole('button', { name: /apply group|aplicar grupo/i });
    expect(applyButton).toHaveClass('bg-green-600', 'text-white', 'rounded-lg');
    fireEvent.click(applyButton);

    expect(onCreateExemption).toHaveBeenCalledWith('machine-1', 'group-x');
  });

  it('labels operational exemptions before schedule exemptions', () => {
    const operational = {
      ...buildExemption(),
      id: 'exemption-admin',
      source: 'operational' as const,
      scheduleId: null,
      reason: 'Incidencia',
    };

    render(
      <ClassroomMachinesCard
        {...buildProps({
          exemptionByMachineId: new Map([['machine-1', operational]]),
        })}
      />
    );

    expect(screen.getByText(/Timed/)).toBeInTheDocument();
    expect(screen.getByText(/Incidencia/)).toBeInTheDocument();
  });

  it('renders the config posture line for machines that report it', () => {
    const props = buildProps({
      classroom: buildClassroom({
        machines: [
          {
            id: 'machine-1',
            hostname: 'pc-01',
            lastSeen: '2026-03-06T08:00:00.000Z',
            status: 'online',
            configPosture: { sinkholeFastFail: 'true', rfc1918EgressMode: 'restricted' },
          },
          {
            id: 'machine-2',
            hostname: 'pc-02',
            lastSeen: null,
            status: 'offline',
          },
        ],
      }),
      exemptionByMachineId: new Map<string, ClassroomExemption>(),
    });
    render(<ClassroomMachinesCard {...props} />);

    const postureLine = screen.getByText(/Fast answer for blocked sites: true/);
    expect(postureLine).toBeInTheDocument();
    expect(postureLine.textContent).toContain('Local network access (RFC 1918): restricted');
    // Only the reporting machine gets a posture line.
    expect(screen.getAllByText(/Technical diagnostics:/)).toHaveLength(1);
  });

  it('says nothing about virtual machines, which have their own place', () => {
    const props = buildProps({
      classroom: buildClassroom({
        machines: [
          {
            id: 'machine-1',
            hostname: 'pc-01',
            lastSeen: '2026-03-06T08:00:00.000Z',
            status: 'online',
            configPosture: { vmInternet: 'blocked' },
          },
        ],
      }),
      exemptionByMachineId: new Map<string, ClassroomExemption>(),
    });
    render(<ClassroomMachinesCard {...props} />);

    expect(screen.queryByText(/Technical diagnostics:/)).not.toBeInTheDocument();
    expect(screen.queryByText(/virtual machines/i)).not.toBeInTheDocument();
  });

  it('renders no posture line when machines do not report configPosture', () => {
    const props = buildProps({ exemptionByMachineId: new Map<string, ClassroomExemption>() });
    render(<ClassroomMachinesCard {...props} />);

    expect(screen.queryByText(/Technical diagnostics:/)).not.toBeInTheDocument();
  });

  it('shows a degraded Firefox registration line with last-checked tooltip', () => {
    const classroom = buildClassroom({
      machines: [
        {
          id: 'machine-1',
          hostname: 'pc-01',
          lastSeen: '2026-03-06T08:00:00.000Z',
          status: 'online',
          firefoxRegistration: {
            registered: 2,
            targetCount: 3,
            lastCheckedAt: '2026-07-02T10:00:00.000Z',
          },
        },
      ],
    });
    render(
      <ClassroomMachinesCard {...buildProps({ classroom, exemptionByMachineId: new Map() })} />
    );

    const label = screen.getByText('Firefox extension: 2/3 profiles');
    expect(label).toHaveClass('text-amber-600');
    expect(label).toHaveAttribute('title', expect.stringContaining('Last checked:'));
    expect(label).toHaveAttribute('title', expect.stringContaining('2/3 profiles'));
  });

  it('renders full registration neutrally and omits the line for non-reporting machines', () => {
    const classroom = buildClassroom({
      machines: [
        {
          id: 'machine-1',
          hostname: 'pc-01',
          lastSeen: '2026-03-06T08:00:00.000Z',
          status: 'online',
          firefoxRegistration: { registered: 3, targetCount: 3 },
        },
        {
          id: 'machine-2',
          hostname: 'pc-02',
          lastSeen: null,
          status: 'offline',
        },
      ],
    });
    render(
      <ClassroomMachinesCard {...buildProps({ classroom, exemptionByMachineId: new Map() })} />
    );

    const label = screen.getByText('Firefox extension: 3/3 profiles');
    expect(label).toHaveClass('text-slate-500');
    expect(label).toHaveAttribute('title', label.textContent);
    // machine-2 sent no firefoxRegistration (old agent): no Firefox line at all.
    expect(screen.getAllByText(/Firefox extension:/)).toHaveLength(1);
  });

  describe('machine removal', () => {
    const decommission = (
      overrides: Partial<NonNullable<NonNullable<Classroom['machines']>[number]['decommission']>>
    ) => ({
      state: 'pending' as const,
      requestedAt: '2026-12-05T10:00:00.000Z',
      startedAt: null,
      attempt: null,
      failedAt: null,
      lastError: null,
      ...overrides,
    });

    const withDecommission = (
      value: ReturnType<typeof decommission> | null
    ): Partial<React.ComponentProps<typeof ClassroomMachinesCard>> => {
      const classroom = buildClassroom();
      classroom.machines = classroom.machines?.map((m) =>
        m.id === 'machine-1' ? { ...m, decommission: value } : m
      );
      return { classroom, exemptionByMachineId: new Map() };
    };

    it('opens the dialog from Remove PC and forwards the choice', () => {
      const props = buildProps(withDecommission(null));
      render(<ClassroomMachinesCard {...props} />);
      expect(screen.queryByRole('menuitem')).not.toBeInTheDocument();
      openRowMenu('pc-01');
      fireEvent.click(screen.getByRole('menuitem', { name: 'Remove computer' }));
      fireEvent.click(screen.getByRole('radio', { name: /remove without uninstalling/i }));
      fireEvent.click(screen.getByRole('button', { name: 'Confirm' }));
      expect(props.onForgetMachine).toHaveBeenCalledWith('machine-1');
    });

    it('pending shows Cancel and forget, and Cancel calls onCancelDecommission', () => {
      const props = buildProps(withDecommission(decommission({ state: 'pending' })));
      render(<ClassroomMachinesCard {...props} />);
      expect(screen.getByText(/Uninstall pending since/)).toBeInTheDocument();
      openRowMenu('pc-01');
      expect(screen.getByRole('menuitem', { name: 'Remove without uninstalling' })).toBeEnabled();
      fireEvent.click(screen.getByRole('menuitem', { name: 'Cancel' }));
      expect(props.onCancelDecommission).toHaveBeenCalledWith('machine-1');
    });

    it('wraps the status and pending lines below md instead of cutting them', () => {
      render(
        <ClassroomMachinesCard
          {...buildProps(withDecommission(decommission({ state: 'pending' })))}
        />
      );

      const pending = screen.getByText(/Uninstall pending since/);
      for (const line of [pending.parentElement?.firstElementChild, pending]) {
        expect(line).toHaveClass('md:truncate', 'touch:whitespace-normal', 'touch:text-clip');
        expect(line).not.toHaveClass('truncate');
        expect(line).toHaveAttribute('title', line?.textContent);
      }
    });

    it('started hides Cancel and shows attempt n/5 with lastError', () => {
      const props = buildProps(
        withDecommission(decommission({ state: 'started', attempt: 2, lastError: 'access denied' }))
      );
      render(<ClassroomMachinesCard {...props} />);
      expect(screen.getByText(/Uninstalling… since/)).toBeInTheDocument();
      expect(screen.getByText(/attempt 2\/5 failed: access denied/)).toBeInTheDocument();
      openRowMenu('pc-01');
      expect(screen.queryByRole('menuitem', { name: 'Cancel' })).not.toBeInTheDocument();
      expect(
        screen.getByRole('menuitem', { name: 'Remove without uninstalling' })
      ).toBeInTheDocument();
    });

    it('failed shows lastError and only forget, with no retry', () => {
      const props = buildProps(
        withDecommission(decommission({ state: 'failed', lastError: 'locked' }))
      );
      render(<ClassroomMachinesCard {...props} />);
      expect(screen.getByText('Uninstall failed: locked')).toBeInTheDocument();
      openRowMenu('pc-01');
      expect(screen.queryByRole('menuitem', { name: 'Cancel' })).not.toBeInTheDocument();
      expect(screen.queryByRole('menuitem', { name: /retry/i })).not.toBeInTheDocument();
      fireEvent.click(screen.getByRole('menuitem', { name: 'Remove without uninstalling' }));
      expect(props.onForgetMachine).not.toHaveBeenCalled();
      expect(screen.getByRole('radio', { name: /remove without uninstalling/i })).toBeChecked();
      expect(screen.getByText(/it will browse without a filter/)).toBeInTheDocument();
      fireEvent.click(screen.getByRole('button', { name: 'Confirm' }));
      expect(props.onForgetMachine).toHaveBeenCalledWith('machine-1');
    });

    it('removal actions are hidden when admin is false', () => {
      const props = buildProps({
        ...withDecommission(decommission({ state: 'pending' })),
        admin: false,
      });
      render(<ClassroomMachinesCard {...props} />);
      expect(screen.queryByRole('button', { name: /More actions for/ })).not.toBeInTheDocument();
    });
  });

  it('hides technical diagnostics by default for teachers behind a toggle button', () => {
    render(
      <ClassroomMachinesCard
        {...buildProps({
          admin: false,
          classroom: buildClassroom({
            machines: [
              {
                id: 'machine-1',
                hostname: 'pc-01',
                lastSeen: '2026-03-06T08:00:00.000Z',
                status: 'online',
                configPosture: { sinkholeFastFail: 'true' },
                firefoxRegistration: { registered: 2, targetCount: 3 },
              },
            ],
          }),
          exemptionByMachineId: new Map(),
        })}
      />
    );

    expect(screen.queryByText(/Technical diagnostics:/)).not.toBeInTheDocument();
    expect(screen.queryByText(/Firefox extension:/)).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Show technical diagnostics' }));

    expect(screen.getByText(/Technical diagnostics:/)).toBeInTheDocument();
    expect(screen.getByText('Firefox extension: 2/3 profiles')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Hide technical diagnostics' })).toBeInTheDocument();
  });

  it('filters machines by search query and shows empty search message', () => {
    render(
      <ClassroomMachinesCard
        {...buildProps({
          admin: false,
          exemptionByMachineId: new Map(),
        })}
      />
    );

    const search = screen.getByPlaceholderText('Search computer...');
    fireEvent.change(search, { target: { value: 'pc-02' } });
    expect(screen.queryByText('pc-01')).not.toBeInTheDocument();
    expect(screen.getByText('pc-02')).toBeInTheDocument();

    fireEvent.change(search, { target: { value: 'missing-host' } });
    expect(screen.getByText('No computers match your search.')).toBeInTheDocument();
  });

  it('supports bulk timed exemptions with sub-hour presets and quick reason chips', () => {
    const onCreateOperationalExemption = vi.fn();
    render(
      <ClassroomMachinesCard
        {...buildProps({
          admin: false,
          classroom: buildClassroom({ currentGroupSource: 'default' }),
          exemptionByMachineId: new Map(),
          hasActiveSchedule: false,
          onCreateOperationalExemption,
        })}
      />
    );

    fireEvent.click(screen.getByLabelText('Select all'));
    for (const name of ['Exempt selected (2)', 'Clear']) {
      expect(screen.getByRole('button', { name })).toHaveClass('touch:min-h-11');
    }
    fireEvent.click(screen.getByRole('button', { name: 'Exempt selected (2)' }));

    expect(screen.getByText('Exempt 2 computers')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: '15 min' }));
    fireEvent.click(screen.getByRole('button', { name: 'Exam or test' }));
    fireEvent.click(screen.getByRole('button', { name: 'Create exemption' }));

    expect(onCreateOperationalExemption).toHaveBeenNthCalledWith(
      1,
      'machine-1',
      1,
      'Exam or test',
      null,
      15
    );
    expect(onCreateOperationalExemption).toHaveBeenNthCalledWith(
      2,
      'machine-2',
      1,
      'Exam or test',
      null,
      15
    );
  });

  it('supports bulk schedule group apply for selected machines during a class', () => {
    const onCreateExemption = vi.fn();
    render(
      <ClassroomMachinesCard
        {...buildProps({
          admin: false,
          classroom: buildClassroom({ currentGroupSource: 'schedule' }),
          exemptionByMachineId: new Map(),
          hasActiveSchedule: true,
          groups: [{ id: 'group-x', name: 'Group X', enabled: true }],
          onCreateExemption,
        })}
      />
    );

    fireEvent.click(screen.getByLabelText('Select pc-01'));
    fireEvent.click(screen.getByLabelText('Select pc-02'));
    const bulkSelect = document.getElementById('bulk-exemption-group') as HTMLSelectElement;
    fireEvent.change(bulkSelect, { target: { value: 'group-x' } });
    expect(screen.getByRole('button', { name: 'Apply to 2' })).toHaveClass('touch:min-h-11');
    fireEvent.click(screen.getByRole('button', { name: 'Apply to 2' }));

    expect(onCreateExemption).toHaveBeenNthCalledWith(1, 'machine-1', 'group-x');
    expect(onCreateExemption).toHaveBeenNthCalledWith(2, 'machine-2', 'group-x');
  });

  it('filters computers with counted diagnostic chips', () => {
    const classroom = buildClassroom({
      machines: [
        {
          id: 'machine-1',
          hostname: 'pc-01',
          lastSeen: null,
          status: 'online',
          firefoxRegistration: { registered: 3, targetCount: 3 },
        },
        { id: 'machine-2', hostname: 'pc-02', lastSeen: null, status: 'offline' },
        {
          id: 'machine-3',
          hostname: 'pc-03',
          lastSeen: null,
          status: 'stale',
          firefoxRegistration: { registered: 1, targetCount: 3 },
        },
      ],
    });
    render(<ClassroomMachinesCard {...buildProps({ classroom })} />);
    const shown = () => screen.queryAllByText(/^pc-0\d$/).map((node) => node.textContent);
    const chip = (name: RegExp) => screen.getByRole('button', { name });

    expect(chip(/^All\s*3$/)).toHaveAttribute('aria-pressed', 'true');
    for (const [name, expected] of [
      [/^Online\s*1$/, ['pc-01']],
      [/^Offline\s*2$/, ['pc-02', 'pc-03']],
      [/^Firefox alerts\s*1$/, ['pc-03']],
      [/^Exempted\s*1$/, ['pc-01']],
      [/^All\s*3$/, ['pc-01', 'pc-02', 'pc-03']],
    ] as const) {
      fireEvent.click(chip(name));
      expect(shown()).toEqual(expected);
    }
  });

  it('keeps the diagnostics lines whole on touch and titled where a mouse can cut them', () => {
    const classroom = buildClassroom();
    classroom.machines = classroom.machines?.map((m) => ({
      ...m,
      configPosture: { sinkholeFastFail: 'true' },
    }));
    render(<ClassroomMachinesCard {...buildProps({ classroom })} />);

    for (const line of screen.getAllByText(/Technical diagnostics:/)) {
      expect(line).toHaveClass('md:truncate', 'touch:whitespace-normal', 'touch:text-clip');
      expect(line).toHaveAttribute('title', line.textContent);
    }
  });

  it('keeps exempting as the primary row action beside the menu', () => {
    render(<ClassroomMachinesCard {...buildProps({ exemptionByMachineId: new Map() })} />);
    expect(screen.getAllByRole('button', { name: 'Exempt' })).toHaveLength(2);
    expect(screen.getAllByRole('button', { name: /More actions for/ })).toHaveLength(2);
    expect(screen.queryByRole('button', { name: 'Remove computer' })).not.toBeInTheDocument();
  });

  it('lets the exemption label give way before the machine name, wrapping below md and on touch', () => {
    render(
      <ClassroomMachinesCard
        {...buildProps({
          exemptionByMachineId: new Map([
            ['machine-1', { ...buildExemption(), source: 'operational', reason: 'Practical exam' }],
          ]),
        })}
      />
    );

    const label = screen.getByText(/no restriction/);
    expect(label).toHaveAttribute('title', label.textContent);
    expect(label.textContent).toContain('Practical exam');
    expect(label).toHaveClass('min-w-16', 'break-words', 'rounded-lg');
    expect(label).toHaveClass('md:truncate', 'md:rounded-full');
    expect(label).toHaveClass('touch:whitespace-normal', 'touch:text-clip', 'touch:rounded-lg');
    expect(label).not.toHaveClass('truncate');
    expect(label).not.toHaveClass('rounded-full');
    expect(screen.getByText('pc-01').parentElement).toHaveClass(
      'min-w-24',
      'flex-auto',
      'md:touch:min-w-48'
    );
  });

  it('puts name and status above the controls below md', () => {
    render(<ClassroomMachinesCard {...buildProps()} />);

    const row = screen.getByText('pc-02').closest('div.rounded-lg');
    expect(row).toHaveClass('flex-col', 'md:flex-row');
    for (const half of Array.from(row?.children ?? [])) {
      expect(half).toHaveClass('md:contents');
    }
  });

  describe('unprotected machines', () => {
    const unprotectedHealth = (overrides: Partial<MachineHealth> = {}): MachineHealth => ({
      status: 'HEALTHY',
      reasonCodes: ['fail_open_activated'],
      firewallActive: true,
      dnsResolving: true,
      reportedAt: '2026-12-29T10:00:00.000Z',
      ...overrides,
    });
    const withHealth = (health: MachineHealth | null | undefined) => {
      const classroom = buildClassroom();
      classroom.machines = classroom.machines?.map((machine) =>
        machine.id === 'machine-1'
          ? {
              ...machine,
              ...(health === undefined ? {} : { health }),
            }
          : machine
      );
      return classroom;
    };

    it('shows the red reason line for a connected unprotected machine, also for teachers', () => {
      render(
        <ClassroomMachinesCard
          {...buildProps({
            admin: false,
            classroom: withHealth(unprotectedHealth()),
            exemptionByMachineId: new Map(),
          })}
        />
      );

      const line = screen.getByText('Unprotected: the web filter was turned off by a failure');
      expect(line).toHaveClass('text-red-600');
      expect(screen.queryByText(/Technical diagnostics:/)).not.toBeInTheDocument();
    });

    it('translates every reason', () => {
      const cases = [
        [unprotectedHealth(), 'the web filter was turned off by a failure'],
        [
          unprotectedHealth({
            status: 'HEALTHY',
            reasonCodes: ['appcontrol_edition_not_enforced'],
          }),
          'any program can be opened',
        ],
        [
          unprotectedHealth({ status: 'TAMPERED', reasonCodes: [] }),
          'OpenPath files fail the integrity check',
        ],
      ] as const;
      for (const [health, reason] of cases) {
        const view = render(
          <ClassroomMachinesCard
            {...buildProps({
              classroom: withHealth(health),
              exemptionByMachineId: new Map(),
            })}
          />
        );
        expect(screen.getByText(`Unprotected: ${reason}`)).toBeInTheDocument();
        view.unmount();
      }
    });

    it('shows nothing for checked, missing or offline reports', () => {
      for (const health of [unprotectedHealth({ reasonCodes: [] }), null, undefined] as const) {
        const view = render(
          <ClassroomMachinesCard
            {...buildProps({
              classroom: withHealth(health),
              exemptionByMachineId: new Map(),
            })}
          />
        );
        expect(screen.queryByText(/Unprotected:/)).not.toBeInTheDocument();
        view.unmount();
      }

      const offlineClassroom = buildClassroom();
      offlineClassroom.machines = offlineClassroom.machines?.map((machine) =>
        machine.id === 'machine-2' ? { ...machine, health: unprotectedHealth() } : machine
      );
      render(
        <ClassroomMachinesCard
          {...buildProps({ classroom: offlineClassroom, exemptionByMachineId: new Map() })}
        />
      );
      expect(screen.queryByText(/Unprotected:/)).not.toBeInTheDocument();
    });

    it('shows nothing in a free browsing classroom or while decommissioning', () => {
      const free = render(
        <ClassroomMachinesCard
          {...buildProps({
            classroom: {
              ...withHealth(unprotectedHealth()),
              currentGroupId: null,
              activeGroupUnrestricted: true,
              currentGroupSource: 'manual',
            },
            exemptionByMachineId: new Map(),
          })}
        />
      );
      expect(screen.queryByText(/Unprotected:/)).not.toBeInTheDocument();
      free.unmount();

      const noGroup = render(
        <ClassroomMachinesCard
          {...buildProps({
            classroom: {
              ...withHealth(unprotectedHealth()),
              currentGroupId: null,
              currentGroupSource: 'none',
            },
            exemptionByMachineId: new Map(),
          })}
        />
      );
      expect(screen.queryByText(/Unprotected:/)).not.toBeInTheDocument();
      noGroup.unmount();

      const decommissioning = buildClassroom();
      decommissioning.machines = decommissioning.machines?.map((machine) =>
        machine.id === 'machine-1'
          ? {
              ...machine,
              health: unprotectedHealth(),
              decommission: {
                state: 'pending',
                requestedAt: '2026-12-29T10:00:00.000Z',
                startedAt: null,
                attempt: null,
                failedAt: null,
                lastError: null,
              },
            }
          : machine
      );
      render(
        <ClassroomMachinesCard
          {...buildProps({ classroom: decommissioning, exemptionByMachineId: new Map() })}
        />
      );
      expect(screen.queryByText(/Unprotected:/)).not.toBeInTheDocument();
    });

    it('hides the line only for an unrestricted exemption, not a group exemption', () => {
      const unrestricted = render(
        <ClassroomMachinesCard
          {...buildProps({
            classroom: withHealth(unprotectedHealth()),
            exemptionByMachineId: new Map([['machine-1', { ...buildExemption(), groupId: null }]]),
          })}
        />
      );
      expect(screen.queryByText(/Unprotected:/)).not.toBeInTheDocument();
      unrestricted.unmount();

      render(
        <ClassroomMachinesCard
          {...buildProps({
            classroom: withHealth(unprotectedHealth()),
            exemptionByMachineId: new Map([
              ['machine-1', { ...buildExemption(), groupId: 'group-default' }],
            ]),
            groups: [{ id: 'group-default', name: 'Group Default', enabled: true }],
          })}
        />
      );
      expect(
        screen.getByText('Unprotected: the web filter was turned off by a failure')
      ).toBeInTheDocument();
    });
  });
});
