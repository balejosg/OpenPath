import type React from 'react';
import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import type { Classroom } from '../../../types';
import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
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

  it('lets a classroom card be focused and selected with Enter or Space', () => {
    const props = buildProps();
    render(<ClassroomListPane {...props} />);

    const card = screen.getByRole('button', { name: 'Aula 2' });
    expect(card).toHaveAttribute('tabindex', '0');
    expect(card).toHaveAttribute('aria-pressed', 'false');
    expect(screen.getByRole('button', { name: 'Aula 1' })).toHaveAttribute('aria-pressed', 'true');

    fireEvent.keyDown(card, { key: 'Enter' });
    fireEvent.keyDown(card, { key: ' ' });
    fireEvent.keyDown(card, { key: 'a' });

    expect(props.onSelectClassroom).toHaveBeenCalledTimes(2);
    expect(props.onSelectClassroom).toHaveBeenCalledWith('classroom-2');
  });

  it('does not select the classroom for keys pressed on the favorite toggle', () => {
    const props = buildProps();
    render(<ClassroomListPane {...props} />);

    fireEvent.keyDown(screen.getByTestId('classroom-favorite-toggle-classroom-2'), {
      key: 'Enter',
    });

    expect(props.onSelectClassroom).not.toHaveBeenCalled();
  });
});

describe('ClassroomListPane exclusive access', () => {
  it('marks only the exclusive classrooms, for teachers too', () => {
    render(
      <OpenPathI18nProvider locale="es">
        <ClassroomListPane
          {...buildProps({
            filteredClassrooms: [
              buildClassroom({ id: 'classroom-1', name: 'Aula 1', exclusiveAccess: true }),
              buildClassroom({ id: 'classroom-2', name: 'Aula 2' }),
            ],
          })}
        />
      </OpenPathI18nProvider>
    );

    expect(screen.getByRole('button', { name: 'Aula 1' })).toHaveTextContent('Exclusiva');
    expect(screen.getByRole('button', { name: 'Aula 2' })).not.toHaveTextContent('Exclusiva');
  });
});

describe('ClassroomListPane as one of two screens', () => {
  it('takes the page height below xl and scrolls inside its box only from xl', () => {
    const { container } = render(<ClassroomListPane {...buildProps()} />);

    const list = container.querySelector('.custom-scrollbar');
    expect(list?.className).not.toContain('max-h-');
    expect(list).toHaveClass('xl:overflow-y-auto');
    expect(list).not.toHaveClass('overflow-y-auto');
  });

  it('can be hidden below xl while staying shown from xl', () => {
    const { container, rerender } = render(<ClassroomListPane {...buildProps()} />);
    expect(container.firstElementChild).toHaveClass('flex');
    expect(container.firstElementChild).not.toHaveClass('hidden');

    rerender(<ClassroomListPane {...buildProps()} hiddenBelowXl />);

    expect(container.firstElementChild).toHaveClass('hidden', 'xl:flex');
    expect(container.firstElementChild).not.toHaveClass('flex');
  });

  it('marks each card and the search field so that focus can return to them', () => {
    render(<ClassroomListPane {...buildProps()} />);

    expect(screen.getByRole('button', { name: 'Aula 2' })).toHaveAttribute(
      'data-classroom-id',
      'classroom-2'
    );
    expect(screen.getByRole('textbox')).toHaveAttribute('data-classroom-search');
  });
});
