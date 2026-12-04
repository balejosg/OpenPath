import type React from 'react';
import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import type { Classroom } from '../../../types';
import ClassroomListPane from '../ClassroomListPane';

function buildClassroom(overrides: Partial<Classroom> = {}): Classroom {
  return {
    id: 'classroom-1',
    name: 'Aula 1',
    displayName: 'Aula 1',
    defaultGroupId: null,
    defaultGroupDisplayName: null,
    computerCount: 2,
    activeGroup: null,
    currentGroupId: null,
    currentGroupDisplayName: null,
    currentGroupSource: 'none',
    status: 'operational',
    onlineMachineCount: 1,
    machines: [],
    ...overrides,
  };
}

function buildProps(
  overrides: Partial<React.ComponentProps<typeof ClassroomListPane>> = {}
): React.ComponentProps<typeof ClassroomListPane> {
  return {
    admin: false,
    searchQuery: '',
    onSearchChange: vi.fn(),
    onOpenNewModal: vi.fn(),
    isInitialLoading: false,
    loadError: null,
    filteredClassrooms: [
      buildClassroom({ id: 'classroom-1', name: 'Aula 1' }),
      buildClassroom({ id: 'classroom-2', name: 'Aula 2' }),
    ],
    selectedClassroomId: 'classroom-1',
    onSelectClassroom: vi.fn(),
    isFavoriteClassroom: (id: string) => id === 'classroom-2',
    onToggleFavoriteClassroom: vi.fn(),
    groupById: new Map(),
    onRetry: vi.fn(),
    ...overrides,
  };
}

describe('ClassroomListPane favorites', () => {
  it('shows the favorite state of each classroom', () => {
    render(<ClassroomListPane {...buildProps()} />);

    expect(screen.getByTestId('classroom-favorite-toggle-classroom-1')).toHaveAttribute(
      'aria-pressed',
      'false'
    );
    expect(screen.getByTestId('classroom-favorite-toggle-classroom-2')).toHaveAttribute(
      'aria-pressed',
      'true'
    );
  });

  it('toggles the favorite without selecting the classroom', () => {
    const props = buildProps();
    render(<ClassroomListPane {...props} />);

    fireEvent.click(screen.getByTestId('classroom-favorite-toggle-classroom-2'));

    expect(props.onToggleFavoriteClassroom).toHaveBeenCalledWith('classroom-2');
    expect(props.onSelectClassroom).not.toHaveBeenCalled();
  });
});
