import type { ComponentProps } from 'react';
import { fireEvent, render, screen, within } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import type { OneOffScheduleWithPermissions, ScheduleWithPermissions } from '../../../types';
import { WeeklyCalendarMobileList } from '../WeeklyCalendarMobileList';

function buildWeekly(overrides: Partial<ScheduleWithPermissions> = {}): ScheduleWithPermissions {
  return {
    id: 's1',
    classroomId: 'c1',
    dayOfWeek: 1,
    startTime: '10:00',
    endTime: '11:00',
    groupId: 'g1',
    teacherId: 't1',
    recurrence: 'weekly',
    createdAt: '2026-04-01T00:00:00.000Z',
    isMine: true,
    canEdit: true,
    ...overrides,
  };
}

const oneOff: OneOffScheduleWithPermissions = {
  id: 'o1',
  classroomId: 'c1',
  startAt: '2026-04-27T08:00:00',
  endAt: '2026-04-27T09:00:00',
  groupId: 'g2',
  teacherId: 't1',
  recurrence: 'one_off',
  createdAt: '2026-04-01T00:00:00.000Z',
  isMine: true,
  canEdit: true,
};

function renderList(overrides: Partial<ComponentProps<typeof WeeklyCalendarMobileList>> = {}) {
  const props = {
    byDay: new Map([[1, [buildWeekly()]]]),
    oneOffByDay: new Map(),
    weekDates: [27, 28, 29, 30, 1],
    todayKey: null,
    groupColorMap: new Map([['g1', 0]]),
    groupNameMap: new Map([
      ['g1', 'Grupo 1'],
      ['g2', 'Grupo 2'],
    ]),
    onAddClick: vi.fn(),
    onEditClick: vi.fn(),
    onDeleteClick: vi.fn(),
    onOneOffEditClick: vi.fn(),
    onOneOffDeleteClick: vi.fn(),
    ...overrides,
  };
  render(<WeeklyCalendarMobileList {...props} />);
  return props;
}

describe('WeeklyCalendarMobileList', () => {
  it('lists every weekday and adds a schedule to the chosen day', () => {
    const props = renderList();

    expect(screen.getAllByRole('region')).toHaveLength(5);
    expect(
      within(screen.getByRole('region', { name: 'Tuesday' })).getByText('No schedules')
    ).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Add schedule on Wednesday' }));
    expect(props.onAddClick).toHaveBeenCalledWith(3, '08:00');
  });

  it('offers explicit edit and delete buttons on editable schedules', () => {
    const props = renderList();

    fireEvent.click(screen.getByRole('button', { name: 'Edit Grupo 1 10:00-11:00' }));
    fireEvent.click(screen.getByRole('button', { name: 'Delete Grupo 1 10:00-11:00' }));

    expect(props.onEditClick).toHaveBeenCalledWith(expect.objectContaining({ id: 's1' }));
    expect(props.onDeleteClick).toHaveBeenCalledWith(expect.objectContaining({ id: 's1' }));
  });

  it('orders one-off and weekly schedules by start time and routes one-off actions', () => {
    const props = renderList({
      oneOffByDay: new Map([
        [
          1,
          [
            {
              id: 'o1:1:480',
              schedule: oneOff,
              startMinutes: 480,
              endMinutes: 540,
              startTime: '08:00',
              endTime: '09:00',
            },
          ],
        ],
      ]),
    });

    const items = within(screen.getByRole('region', { name: 'Monday' })).getAllByRole('listitem');
    expect(items.map((item) => item.getAttribute('data-testid'))).toEqual([
      'one-off-card-o1:1:480',
      'schedule-card-s1',
    ]);

    fireEvent.click(screen.getByRole('button', { name: 'Edit Grupo 2 08:00-09:00' }));
    fireEvent.click(screen.getByRole('button', { name: 'Delete Grupo 2 08:00-09:00' }));
    expect(props.onOneOffEditClick).toHaveBeenCalledWith(oneOff);
    expect(props.onOneOffDeleteClick).toHaveBeenCalledWith(oneOff);
  });

  it('shows schedules of other teachers without actions or internal ids', () => {
    renderList({
      byDay: new Map([[1, [buildWeekly({ groupId: 'secret-id', canEdit: false })]]]),
    });

    const card = screen.getByTestId('schedule-card-s1');
    expect(card).toHaveTextContent('Reserved by another teacher');
    expect(card).not.toHaveTextContent('secret-id');
    expect(within(card).queryAllByRole('button')).toHaveLength(0);
  });
});
