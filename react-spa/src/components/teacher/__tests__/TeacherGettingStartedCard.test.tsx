import type { ComponentProps } from 'react';
import { fireEvent, render, screen, within } from '@testing-library/react';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { TeacherGettingStartedCard } from '../TeacherGettingStartedCard';

const mockGetCurrentUser = vi.fn<() => { id: string } | null>();

vi.mock('../../../lib/auth', () => ({
  getCurrentUser: () => mockGetCurrentUser(),
}));

function renderCard(overrides: Partial<ComponentProps<typeof TeacherGettingStartedCard>> = {}) {
  return render(
    <TeacherGettingStartedCard
      hasGroups={false}
      hasFavorites={false}
      hasSchedules={false}
      hasClassrooms
      {...overrides}
    />
  );
}

describe('TeacherGettingStartedCard', () => {
  beforeEach(() => {
    localStorage.clear();
    mockGetCurrentUser.mockReturnValue({ id: 'teacher-1' });
  });

  it('runs the action of each step', () => {
    const onOpenGroups = vi.fn();
    const onOpenClassrooms = vi.fn();
    const onBookSchedule = vi.fn();
    renderCard({ onOpenGroups, onOpenClassrooms, onBookSchedule });

    fireEvent.click(screen.getByRole('button', { name: 'Go to groups' }));
    fireEvent.click(screen.getByRole('button', { name: 'Go to classrooms' }));
    fireEvent.click(screen.getByRole('button', { name: 'Book a weekly schedule' }));

    expect(onOpenGroups).toHaveBeenCalledTimes(1);
    expect(onOpenClassrooms).toHaveBeenCalledTimes(1);
    expect(onBookSchedule).toHaveBeenCalledTimes(1);
  });

  it('keeps the guidance when the host offers no navigation', () => {
    renderCard({ hasClassrooms: false });

    expect(screen.getAllByRole('listitem')).toHaveLength(3);
    expect(screen.getByText(/no classrooms available yet/i)).toBeInTheDocument();
    expect(screen.getAllByRole('button')).toHaveLength(1);
  });

  it('marks finished steps as done and drops their action', () => {
    renderCard({ hasGroups: true, onOpenGroups: vi.fn() });

    const step = within(screen.getByTestId('getting-started-step-groups'));
    expect(step.getByLabelText('Done')).toBeInTheDocument();
    expect(step.queryByRole('button')).not.toBeInTheDocument();
  });

  it('remembers the dismissal for that teacher only', () => {
    const first = renderCard();
    fireEvent.click(screen.getByRole('button', { name: 'Hide getting started guide' }));
    expect(screen.queryByTestId('teacher-getting-started')).not.toBeInTheDocument();
    first.unmount();

    const second = renderCard();
    expect(screen.queryByTestId('teacher-getting-started')).not.toBeInTheDocument();
    second.unmount();

    mockGetCurrentUser.mockReturnValue({ id: 'teacher-2' });
    renderCard();
    expect(screen.getByTestId('teacher-getting-started')).toBeInTheDocument();
  });
});
