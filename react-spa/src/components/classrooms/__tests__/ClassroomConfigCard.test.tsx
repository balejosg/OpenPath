import type React from 'react';
import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import type { Classroom } from '../../../types';
import ClassroomConfigCard from '../ClassroomConfigCard';

function buildClassroom(overrides: Partial<Classroom> = {}): Classroom {
  return {
    id: 'classroom-1',
    name: 'Aula 1',
    displayName: 'Aula 1',
    defaultGroupId: 'group-default',
    defaultGroupDisplayName: 'Grupo Default',
    computerCount: 2,
    activeGroup: null,
    currentGroupId: 'group-default',
    currentGroupDisplayName: 'Grupo Default',
    currentGroupSource: 'default',
    status: 'operational',
    onlineMachineCount: 1,
    machines: [],
    ...overrides,
  };
}

function buildProps(overrides: Partial<React.ComponentProps<typeof ClassroomConfigCard>> = {}) {
  return {
    admin: true,
    allowedGroups: [
      { id: 'group-default', name: 'default', displayName: 'Grupo Default', enabled: true },
      { id: 'group-alt', name: 'alt', displayName: 'Grupo Alterno', enabled: true },
    ],
    classroomConfigError: '',
    activeGroupSelectValue: '',
    defaultGroupSelectValue: 'group-default',
    classroom: buildClassroom(),
    classroomSource: 'default' as const,
    groupById: new Map([
      ['group-default', { id: 'group-default', name: 'default', displayName: 'Grupo Default' }],
      ['group-alt', { id: 'group-alt', name: 'alt', displayName: 'Grupo Alterno' }],
    ]),
    onOpenDeleteDialog: vi.fn(),
    onRequestActiveGroupChange: vi.fn(),
    onDefaultGroupChange: vi.fn(),
    onCaptivePortalDomainsChange: vi.fn(),
    ...overrides,
  };
}

describe('ClassroomConfigCard', () => {
  it('renders classroom metadata and forwards delete actions', () => {
    const props = buildProps();
    render(<ClassroomConfigCard {...props} />);

    expect(screen.getByText('Classroom settings and status')).toBeInTheDocument();
    expect(
      screen.getByText((_, node) => node?.textContent === 'Currently using default by default')
    ).toBeInTheDocument();
    expect(screen.getByText('1 of 2 computers online')).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: /Delete classroom/i }));

    expect(props.onOpenDeleteDialog).toHaveBeenCalledTimes(1);
  });

  it('gates the delete button on the host capability instead of the admin role', () => {
    const { unmount } = render(
      <ClassroomConfigCard {...buildProps({ admin: false, canDelete: true })} />
    );
    expect(screen.getByRole('button', { name: /Delete classroom/i })).toBeInTheDocument();
    unmount();

    render(<ClassroomConfigCard {...buildProps({ admin: false })} />);
    expect(screen.queryByRole('button', { name: /Delete classroom/i })).not.toBeInTheDocument();
  });

  it('shows connected computers as a neutral count and inline config errors', () => {
    render(
      <ClassroomConfigCard
        {...buildProps({
          classroom: buildClassroom({
            status: 'degraded',
            computerCount: 30,
            onlineMachineCount: 12,
          }),
          classroomConfigError: 'You cannot leave the classroom without a default group.',
        })}
      />
    );

    expect(screen.getByText('12 of 30 computers online')).toBeInTheDocument();
    expect(screen.queryByText('Degraded')).not.toBeInTheDocument();
    expect(
      screen.getByText('You cannot leave the classroom without a default group.')
    ).toBeInTheDocument();
  });

  it('shows a grey count when every computer is off and a hint when none are installed', () => {
    const { unmount } = render(
      <ClassroomConfigCard
        {...buildProps({
          classroom: buildClassroom({
            status: 'offline',
            computerCount: 30,
            onlineMachineCount: 0,
          }),
        })}
      />
    );
    const count = screen.getByText('0 of 30 computers online');
    expect(count).toHaveClass('text-slate-600');
    expect(screen.queryByText('Offline')).not.toBeInTheDocument();
    unmount();

    render(
      <ClassroomConfigCard
        {...buildProps({ classroom: buildClassroom({ computerCount: 0, onlineMachineCount: 0 }) })}
      />
    );
    expect(screen.getByText('No computers installed')).toBeInTheDocument();
  });

  it('wraps a long classroom name and tightens the card padding below md', () => {
    const name = 'Laboratorio_de_informatica_y_robotica_de_la_segunda_planta';
    render(<ClassroomConfigCard {...buildProps({ classroom: buildClassroom({ name }) })} />);

    const title = screen.getByRole('heading', { name }).parentElement;
    expect(title).toHaveClass('min-w-0', 'break-words');
    expect(title?.parentElement?.parentElement).toHaveClass('p-4', 'md:p-6');
  });

  it('offers free browsing as an active group option', () => {
    const props = buildProps({ activeGroupSelectValue: '__free_browsing__' });
    render(<ClassroomConfigCard {...props} />);

    const activeSelect = screen.getByLabelText('Active group');
    expect(activeSelect).toHaveValue('__free_browsing__');
    expect(screen.getByRole('option', { name: 'Free browsing (no group)' })).toBeInTheDocument();

    fireEvent.change(activeSelect, { target: { value: '__free_browsing__' } });
    expect(props.onRequestActiveGroupChange).toHaveBeenCalledWith('__free_browsing__');
  });

  it('keeps captive portal typing local and saves the cleaned list once', async () => {
    const props = buildProps({
      classroom: buildClassroom({ captivePortalDomains: ['login.example.test'] }),
    });
    render(<ClassroomConfigCard {...props} />);

    expect(screen.getByLabelText('This network uses a captive portal')).toBeChecked();
    const input = screen.getByLabelText('Captive portal domains');
    const save = screen.getByRole('button', { name: 'Save' });
    expect(save).toBeDisabled();

    for (const value of ['login.example.test,', 'login.example.test, ', 'login.example.test, w']) {
      fireEvent.change(input, { target: { value } });
      expect(input).toHaveValue(value);
    }
    fireEvent.change(input, {
      target: { value: ' login.example.test, wifi.example.test, ' },
    });
    expect(props.onCaptivePortalDomainsChange).not.toHaveBeenCalled();

    fireEvent.click(save);

    await waitFor(() => expect(input).toHaveValue('login.example.test, wifi.example.test'));
    expect(props.onCaptivePortalDomainsChange).toHaveBeenCalledTimes(1);
    expect(props.onCaptivePortalDomainsChange).toHaveBeenCalledWith([
      'login.example.test',
      'wifi.example.test',
    ]);
  });

  it('saves captive portal domains on Enter and keeps the draft when saving fails', async () => {
    const onCaptivePortalDomainsChange = vi.fn().mockResolvedValue(false);
    render(
      <ClassroomConfigCard
        {...buildProps({
          classroom: buildClassroom({ captivePortalDomains: ['login.example.test'] }),
          onCaptivePortalDomainsChange,
        })}
      />
    );
    const input = screen.getByLabelText('Captive portal domains');

    fireEvent.change(input, { target: { value: 'not a domain' } });
    fireEvent.keyDown(input, { key: 'Enter' });

    expect(await screen.findByRole('alert')).toHaveTextContent('Could not save the domains');
    expect(input).toHaveValue('not a domain');
    expect(onCaptivePortalDomainsChange).toHaveBeenCalledTimes(1);
    expect(screen.getByRole('button', { name: 'Save' })).toBeEnabled();
  });

  it('resyncs the captive portal draft only when the classroom or its remote domains change', () => {
    const classroom = buildClassroom({ captivePortalDomains: ['login.example.test'] });
    const props = buildProps({ classroom });
    const { rerender } = render(<ClassroomConfigCard {...props} />);
    const input = screen.getByLabelText('Captive portal domains');
    fireEvent.change(input, { target: { value: 'draft.example.test' } });

    rerender(
      <ClassroomConfigCard
        {...props}
        classroom={{ ...classroom, captivePortalDomains: ['login.example.test'] }}
      />
    );
    expect(input).toHaveValue('draft.example.test');

    rerender(
      <ClassroomConfigCard
        {...props}
        classroom={{ ...classroom, captivePortalDomains: ['other.example.test'] }}
      />
    );
    expect(input).toHaveValue('other.example.test');

    fireEvent.change(input, { target: { value: 'draft.example.test' } });
    rerender(
      <ClassroomConfigCard
        {...props}
        classroom={{
          ...classroom,
          id: 'classroom-2',
          captivePortalDomains: ['other.example.test'],
        }}
      />
    );
    expect(input).toHaveValue('other.example.test');
  });

  it('clears captive portal domains when the portal is switched off', () => {
    const props = buildProps({
      classroom: buildClassroom({ captivePortalDomains: ['login.example.test'] }),
    });
    render(<ClassroomConfigCard {...props} />);

    fireEvent.click(screen.getByLabelText('This network uses a captive portal'));

    expect(props.onCaptivePortalDomainsChange).toHaveBeenCalledWith([]);
    expect(screen.getByLabelText('Captive portal domains')).toHaveValue('');
  });

  it('lets admins enable captive portal editing before domains exist', () => {
    const props = buildProps({
      classroom: buildClassroom({ captivePortalDomains: [] }),
    });
    render(<ClassroomConfigCard {...props} />);

    const toggle = screen.getByLabelText('This network uses a captive portal');
    const input = screen.getByLabelText('Captive portal domains');

    expect(toggle).not.toBeChecked();
    expect(input).toBeDisabled();

    fireEvent.click(toggle);

    expect(input).not.toBeDisabled();
    expect(props.onCaptivePortalDomainsChange).not.toHaveBeenCalled();
  });

  it('hides admin-only captive portal and default-group selector for teachers and renders inline summary + VM slot', () => {
    render(
      <ClassroomConfigCard
        {...buildProps({
          admin: false,
          vmInternetSummary: <div data-testid="vm-summary">VirtualBox status</div>,
        })}
      />
    );

    expect(screen.queryByLabelText('Default group')).not.toBeInTheDocument();
    expect(screen.queryByLabelText('This network uses a captive portal')).not.toBeInTheDocument();
    expect(screen.queryByLabelText('Captive portal domains')).not.toBeInTheDocument();
    expect(screen.getByText(/Default group: default/i)).toBeInTheDocument();
    expect(screen.getByTestId('vm-summary')).toBeInTheDocument();
  });
});
