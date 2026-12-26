import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import WeeklyCalendar from '../WeeklyCalendar';
import type { OneOffScheduleWithPermissions, ScheduleWithPermissions } from '../../types';
import { getWeekMonday } from '../teacher/teacher-schedule-model';

function dayOfWeekFrom(monday: Date, weeks: number, dayIndex: number, hour: number): Date {
  const d = new Date(monday);
  d.setDate(d.getDate() + weeks * 7 + dayIndex);
  d.setHours(hour, 0, 0, 0);
  return d;
}

describe('WeeklyCalendar Component', () => {
  const groups = [
    { id: 'g1', displayName: 'Grupo 1' },
    { id: 'g2', displayName: 'Grupo 2' },
  ];

  it('renders day headers and time column', () => {
    render(
      <WeeklyCalendar
        schedules={[]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={vi.fn()}
        onDeleteClick={vi.fn()}
      />
    );

    expect(screen.getByText('Time')).toBeInTheDocument();
    expect(screen.getByText('Monday')).toBeInTheDocument();
    expect(screen.getByText('Friday')).toBeInTheDocument();
  });

  it('shows the grid from md upwards and the daily list below it', () => {
    render(
      <WeeklyCalendar
        schedules={[]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={vi.fn()}
        onDeleteClick={vi.fn()}
      />
    );

    expect(screen.getByTestId('weekly-calendar-scroll')).toHaveClass('hidden', 'md:block');
    const mobile = screen.getByTestId('weekly-calendar-mobile');
    expect(mobile).toHaveClass('md:hidden');
    expect(within(mobile).getByRole('region', { name: 'Monday' })).toBeInTheDocument();
  });

  it('calls onAddClick when clicking an hour cell', () => {
    const onAddClick = vi.fn();
    render(
      <WeeklyCalendar
        schedules={[]}
        groups={groups}
        onAddClick={onAddClick}
        onEditClick={vi.fn()}
        onDeleteClick={vi.fn()}
      />
    );

    // Click a known hour cell via aria-label
    const cell = screen.getByRole('button', { name: 'Add Monday 07:00' });
    fireEvent.click(cell);

    expect(onAddClick).toHaveBeenCalled();
    const [dayOfWeek, startTime] = onAddClick.mock.calls[0] as unknown as [number, string];
    expect(dayOfWeek).toBe(1);
    expect(startTime).toBe('07:00');
  });

  it('renders a schedule block and calls onEditClick when editable', () => {
    const onEditClick = vi.fn();
    const schedule: ScheduleWithPermissions = {
      id: 's1',
      classroomId: 'c1',
      dayOfWeek: 1,
      startTime: '08:00',
      endTime: '09:00',
      groupId: 'g1',
      teacherId: 't1',
      recurrence: 'weekly',
      createdAt: new Date().toISOString(),
      updatedAt: undefined,
      isMine: true,
      canEdit: true,
    };

    render(
      <WeeklyCalendar
        schedules={[schedule]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={onEditClick}
        onDeleteClick={vi.fn()}
      />
    );

    const block = screen.getByTestId('schedule-block-s1');
    fireEvent.click(block);
    expect(onEditClick).toHaveBeenCalledWith(schedule);
  });

  it('renders a reserved block when schedule is not editable and group is unknown', () => {
    const onEditClick = vi.fn();
    const schedule: ScheduleWithPermissions = {
      id: 's2',
      classroomId: 'c1',
      dayOfWeek: 2,
      startTime: '08:00',
      endTime: '09:00',
      groupId: 'g-unknown',
      teacherId: 't-other',
      recurrence: 'weekly',
      createdAt: new Date().toISOString(),
      updatedAt: undefined,
      isMine: false,
      canEdit: false,
    };

    render(
      <WeeklyCalendar
        schedules={[schedule]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={onEditClick}
        onDeleteClick={vi.fn()}
      />
    );

    const block = screen.getByTestId('schedule-block-s2');
    expect(block).toHaveTextContent('Reserved by another teacher');

    fireEvent.click(block);
    expect(onEditClick).not.toHaveBeenCalled();

    expect(block.querySelectorAll('button')).toHaveLength(0);
  });

  it('renders readable schedule details from API metadata for non-editable blocks', () => {
    const schedule: ScheduleWithPermissions = {
      id: 's3',
      classroomId: 'c1',
      dayOfWeek: 3,
      startTime: '10:00',
      endTime: '11:00',
      groupId: 'g-hidden',
      groupDisplayName: 'Plan Teacher B',
      teacherId: 't-hidden',
      teacherName: 'Teacher B',
      recurrence: 'weekly',
      createdAt: new Date().toISOString(),
      updatedAt: undefined,
      isMine: false,
      canEdit: false,
    };

    render(
      <WeeklyCalendar
        schedules={[schedule]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={vi.fn()}
        onDeleteClick={vi.fn()}
      />
    );

    const block = screen.getByTestId('schedule-block-s3');
    expect(block).toHaveTextContent('Plan Teacher B');
    expect(block).toHaveAttribute('title', expect.stringContaining('Teacher B'));
  });

  it('calls onAddClick via keyboard Enter on an hour cell', () => {
    const onAddClick = vi.fn();
    render(
      <WeeklyCalendar
        schedules={[]}
        groups={groups}
        onAddClick={onAddClick}
        onEditClick={vi.fn()}
        onDeleteClick={vi.fn()}
      />
    );

    const cell = screen.getByRole('button', { name: 'Add Monday 08:00' });
    fireEvent.keyDown(cell, { key: 'Enter' });
    expect(onAddClick).toHaveBeenCalled();
    const [dayOfWeek, startTime] = onAddClick.mock.calls[0] as unknown as [number, string];
    expect(dayOfWeek).toBe(1);
    expect(startTime).toBe('08:00');
  });

  it('calls onAddClick via keyboard Space on an hour cell', () => {
    const onAddClick = vi.fn();
    render(
      <WeeklyCalendar
        schedules={[]}
        groups={groups}
        onAddClick={onAddClick}
        onEditClick={vi.fn()}
        onDeleteClick={vi.fn()}
      />
    );

    const cell = screen.getByRole('button', { name: 'Add Tuesday 09:00' });
    fireEvent.keyDown(cell, { key: ' ' });
    expect(onAddClick).toHaveBeenCalled();
  });

  it('calls onDeleteClick when delete button is clicked on an editable schedule block', () => {
    const onDeleteClick = vi.fn();
    const schedule: ScheduleWithPermissions = {
      id: 's4',
      classroomId: 'c1',
      dayOfWeek: 1,
      startTime: '08:00',
      endTime: '09:00',
      groupId: 'g1',
      teacherId: 't1',
      recurrence: 'weekly',
      createdAt: new Date().toISOString(),
      updatedAt: undefined,
      isMine: true,
      canEdit: true,
    };

    render(
      <WeeklyCalendar
        schedules={[schedule]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={vi.fn()}
        onDeleteClick={onDeleteClick}
      />
    );

    const deleteBtn = screen.getByTitle('Delete');
    fireEvent.click(deleteBtn);
    expect(onDeleteClick).toHaveBeenCalledWith(schedule);
  });

  it('calls onEditClick when the edit icon button is clicked inside an editable schedule block', () => {
    const onEditClick = vi.fn();
    const schedule: ScheduleWithPermissions = {
      id: 's6',
      classroomId: 'c1',
      dayOfWeek: 3,
      startTime: '08:00',
      endTime: '09:00',
      groupId: 'g1',
      teacherId: 't1',
      recurrence: 'weekly',
      createdAt: new Date().toISOString(),
      updatedAt: undefined,
      isMine: true,
      canEdit: true,
    };

    render(
      <WeeklyCalendar
        schedules={[schedule]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={onEditClick}
        onDeleteClick={vi.fn()}
      />
    );

    const editBtn = screen.getByTitle('Edit');
    fireEvent.click(editBtn);
    expect(onEditClick).toHaveBeenCalledWith(schedule);
  });

  it('calls onEditClick via keyboard Enter on an editable schedule block', () => {
    const onEditClick = vi.fn();
    const schedule: ScheduleWithPermissions = {
      id: 's5',
      classroomId: 'c1',
      dayOfWeek: 2,
      startTime: '08:00',
      endTime: '09:00',
      groupId: 'g1',
      teacherId: 't1',
      recurrence: 'weekly',
      createdAt: new Date().toISOString(),
      updatedAt: undefined,
      isMine: true,
      canEdit: true,
    };

    render(
      <WeeklyCalendar
        schedules={[schedule]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={onEditClick}
        onDeleteClick={vi.fn()}
      />
    );

    const block = screen.getByTestId('schedule-block-s5');
    fireEvent.keyDown(block, { key: 'Enter' });
    expect(onEditClick).toHaveBeenCalledWith(schedule);
  });

  it('navigates between weeks and shows one-off assignments only in their week', () => {
    const onOneOffEditClick = vi.fn();
    const monday = getWeekMonday(new Date());
    const nextWednesday = dayOfWeekFrom(monday, 1, 2, 10);
    const oneOff: OneOffScheduleWithPermissions = {
      id: 'o1',
      classroomId: 'c1',
      startAt: nextWednesday.toISOString(),
      endAt: dayOfWeekFrom(monday, 1, 2, 11).toISOString(),
      groupId: 'g2',
      teacherId: 't1',
      recurrence: 'one_off',
      createdAt: new Date().toISOString(),
      isMine: true,
      canEdit: true,
    };

    render(
      <WeeklyCalendar
        schedules={[]}
        groups={groups}
        oneOffSchedules={[oneOff]}
        onAddClick={vi.fn()}
        onEditClick={vi.fn()}
        onDeleteClick={vi.fn()}
        onOneOffEditClick={onOneOffEditClick}
        onOneOffDeleteClick={vi.fn()}
      />
    );

    const todayButton = screen.getByRole('button', { name: 'Today' });
    expect(todayButton).toBeDisabled();
    expect(screen.queryByTestId('one-off-block-o1:3:600')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Next week' }));
    expect(todayButton).toBeEnabled();
    expect(screen.getByText(String(nextWednesday.getDate()))).toBeInTheDocument();
    const block = screen.getByTestId('one-off-block-o1:3:600');
    expect(block).toHaveTextContent('Grupo 2');
    fireEvent.click(block);
    expect(onOneOffEditClick).toHaveBeenCalledWith(oneOff);

    fireEvent.click(todayButton);
    expect(screen.queryByTestId('one-off-block-o1:3:600')).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Previous week' }));
    expect(screen.getByRole('button', { name: 'Today' })).toBeEnabled();
  });

  it('keeps weekly schedules on every navigated week', () => {
    const schedule: ScheduleWithPermissions = {
      id: 's7',
      classroomId: 'c1',
      dayOfWeek: 4,
      startTime: '12:00',
      endTime: '13:00',
      groupId: 'g1',
      teacherId: 't1',
      recurrence: 'weekly',
      createdAt: new Date().toISOString(),
      isMine: true,
      canEdit: true,
    };

    render(
      <WeeklyCalendar
        schedules={[schedule]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={vi.fn()}
        onDeleteClick={vi.fn()}
      />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Previous week' }));
    expect(screen.getByTestId('schedule-block-s7')).toBeInTheDocument();
  });
});

describe('WeeklyCalendar block actions', () => {
  const groups = [{ id: 'g1', displayName: 'Grupo 1' }];
  const block = (startTime: string, endTime: string): ScheduleWithPermissions => ({
    id: 'touch',
    classroomId: 'c1',
    dayOfWeek: 1,
    startTime,
    endTime,
    groupId: 'g1',
    teacherId: 't1',
    recurrence: 'weekly',
    createdAt: new Date().toISOString(),
    updatedAt: undefined,
    isMine: true,
    canEdit: true,
  });
  const renderBlock = (schedule: ScheduleWithPermissions) =>
    render(
      <WeeklyCalendar
        schedules={[schedule]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={vi.fn()}
        onDeleteClick={vi.fn()}
      />
    );

  it('shows 24px actions on touch devices and keeps delete when only one fits', () => {
    renderBlock(block('08:00', '09:00'));
    const edit = screen.getByTitle('Edit');
    const remove = screen.getByTitle('Delete');
    expect(remove.parentElement).toHaveClass(
      'group-focus-visible/block:opacity-100',
      'group-has-focus-visible/block:opacity-100',
      'touch:opacity-100'
    );
    expect(edit).toHaveClass('touch:size-6', 'touch:@max-[88px]:hidden');
    expect(remove).toHaveClass('touch:size-6');
    expect(remove).not.toHaveClass('touch:@max-[88px]:hidden');
    expect(screen.getByTestId('schedule-block-touch')).toHaveClass('@container');
  });

  it('gives a short block room for the actions and drops the time they would push out', () => {
    renderBlock(block('08:00', '08:30'));
    const shortBlock = screen.getByTestId('schedule-block-touch');
    expect(shortBlock).toHaveClass('touch:min-h-[26px]');
    expect(within(shortBlock).getByText('08:00 – 08:30')).toHaveClass('touch:hidden');
  });

  it.each(['{Enter}', ' '])('leaves "%s" on an action button to that button', async (key) => {
    const user = userEvent.setup();
    const onEditClick = vi.fn();
    const onDeleteClick = vi.fn();
    render(
      <WeeklyCalendar
        schedules={[block('08:00', '09:00')]}
        groups={groups}
        onAddClick={vi.fn()}
        onEditClick={onEditClick}
        onDeleteClick={onDeleteClick}
      />
    );

    screen.getByTitle('Delete').focus();
    await user.keyboard(key);
    expect(onDeleteClick).toHaveBeenCalledTimes(1);
    expect(onEditClick).not.toHaveBeenCalled();

    screen.getByTitle('Edit').focus();
    await user.keyboard(key);
    expect(onEditClick).toHaveBeenCalledTimes(1);

    screen.getByTestId('schedule-block-touch').focus();
    await user.keyboard(key);
    expect(onEditClick).toHaveBeenCalledTimes(2);
    expect(onDeleteClick).toHaveBeenCalledTimes(1);
  });
});
