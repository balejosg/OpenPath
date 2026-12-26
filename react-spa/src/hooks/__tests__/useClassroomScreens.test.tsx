import { act, fireEvent, render, screen } from '@testing-library/react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { useClassroomScreens } from '../useClassroomScreens';

type Options = Parameters<typeof useClassroomScreens>[0];

const ROOMS = [{ id: 'room-1' }, { id: 'room-2' }];

function Harness(props: Options & { cards?: string[] }) {
  const { showDetail, openClassroom, closeDetail, rootRef, backButtonRef } =
    useClassroomScreens(props);
  const cards = props.cards ?? ['room-1', 'room-2'];

  return (
    <div data-testid="scroller">
      <div ref={rootRef}>
        <p>{showDetail ? 'detail screen' : 'list screen'}</p>
        <h2 data-classroom-list-heading tabIndex={-1}>
          Classrooms
        </h2>
        <input data-classroom-search aria-label="search" />
        {cards.map((id) => (
          <button key={id} data-classroom-id={id} onClick={() => openClassroom(id)}>
            {id}
          </button>
        ))}
        <button ref={backButtonRef} onClick={closeDetail}>
          back
        </button>
      </div>
    </div>
  );
}

function options(overrides: Partial<Options & { cards?: string[] }> = {}) {
  return {
    openClassroomId: undefined,
    requestedClassroomId: null,
    shownClassroomId: 'room-1',
    loadedClassrooms: ROOMS,
    ...overrides,
  };
}

const card = (id: string) => screen.getByRole('button', { name: id });
const back = () => screen.getByRole('button', { name: 'back' });

describe('useClassroomScreens', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  describe('which screen shows', () => {
    it('keeps its own state when the host passes none', () => {
      const onOpenClassroom = vi.fn();
      const onCloseDetail = vi.fn();
      const { rerender } = render(<Harness {...options({ onOpenClassroom, onCloseDetail })} />);
      expect(screen.getByText('list screen')).toBeInTheDocument();

      fireEvent.click(card('room-2'));
      rerender(
        <Harness {...options({ onOpenClassroom, onCloseDetail, shownClassroomId: 'room-2' })} />
      );
      expect(screen.getByText('detail screen')).toBeInTheDocument();
      expect(onOpenClassroom).toHaveBeenCalledWith('room-2');

      fireEvent.click(back());
      expect(screen.getByText('list screen')).toBeInTheDocument();
      expect(onCloseDetail).toHaveBeenCalledTimes(1);
    });

    it('starts on the detail when a classroom is requested', () => {
      render(<Harness {...options({ requestedClassroomId: 'room-1' })} />);

      expect(screen.getByText('detail screen')).toBeInTheDocument();
    });

    it('opens the detail for a request that arrives later', () => {
      const { rerender } = render(<Harness {...options()} />);

      rerender(
        <Harness {...options({ requestedClassroomId: 'room-2', shownClassroomId: 'room-2' })} />
      );
      rerender(<Harness {...options({ shownClassroomId: 'room-2' })} />);

      expect(screen.getByText('detail screen')).toBeInTheDocument();
    });

    it('follows the host when it says which classroom is open', () => {
      const { rerender } = render(<Harness {...options({ openClassroomId: null })} />);

      fireEvent.click(card('room-1'));
      expect(screen.getByText('list screen')).toBeInTheDocument();

      rerender(<Harness {...options({ openClassroomId: 'room-1' })} />);
      expect(screen.getByText('detail screen')).toBeInTheDocument();
    });

    it('never shows another classroom in the place of the open one', () => {
      render(<Harness {...options({ openClassroomId: 'room-2' })} />);

      expect(screen.getByText('list screen')).toBeInTheDocument();
    });

    it('stays on the list while there is no classroom to show', () => {
      render(
        <Harness
          {...options({
            openClassroomId: 'room-1',
            shownClassroomId: null,
            loadedClassrooms: null,
          })}
        />
      );

      expect(screen.getByText('list screen')).toBeInTheDocument();
    });
  });

  describe('a classroom that is not in the list', () => {
    const missing = { openClassroomId: 'gone' };

    it('closes the detail once the list is loaded, and only once', () => {
      const onCloseDetail = vi.fn();
      const props = { ...missing, onCloseDetail, shownClassroomId: null };
      const { rerender } = render(<Harness {...options({ ...props, loadedClassrooms: null })} />);
      expect(onCloseDetail).not.toHaveBeenCalled();

      rerender(<Harness {...options(props)} />);
      rerender(<Harness {...options({ ...props, loadedClassrooms: [] })} />);

      expect(onCloseDetail).toHaveBeenCalledTimes(1);
    });

    it('closes the detail when the loaded list is empty', () => {
      const onCloseDetail = vi.fn();
      render(
        <Harness
          {...options({
            ...missing,
            onCloseDetail,
            shownClassroomId: null,
            loadedClassrooms: [],
          })}
        />
      );

      expect(onCloseDetail).toHaveBeenCalledTimes(1);
    });

    it('never shows another classroom as the requested one without a host', () => {
      render(<Harness {...options({ requestedClassroomId: 'gone' })} />);

      expect(screen.getByText('list screen')).toBeInTheDocument();
    });

    it('closes the detail when the open classroom is deleted', () => {
      const onCloseDetail = vi.fn();
      const { rerender } = render(<Harness {...options({ onCloseDetail })} />);
      fireEvent.click(card('room-1'));

      rerender(
        <Harness
          {...options({
            onCloseDetail,
            shownClassroomId: 'room-2',
            loadedClassrooms: [{ id: 'room-2' }],
          })}
        />
      );

      expect(screen.getByText('list screen')).toBeInTheDocument();
      expect(onCloseDetail).toHaveBeenCalledTimes(1);
    });

    it('does not close for the automatic first selection', () => {
      const onCloseDetail = vi.fn();
      const { rerender } = render(<Harness {...options({ onCloseDetail })} />);

      rerender(
        <Harness
          {...options({
            onCloseDetail,
            shownClassroomId: 'room-2',
            loadedClassrooms: [{ id: 'room-2' }],
          })}
        />
      );

      expect(onCloseDetail).not.toHaveBeenCalled();
    });

    it('does not close for a classroom that is no longer open', () => {
      const onCloseDetail = vi.fn();
      const { rerender } = render(
        <Harness {...options({ onCloseDetail, openClassroomId: 'room-1' })} />
      );

      rerender(<Harness {...options({ onCloseDetail, openClassroomId: null })} />);
      rerender(
        <Harness
          {...options({
            onCloseDetail,
            openClassroomId: null,
            shownClassroomId: 'room-2',
            loadedClassrooms: [{ id: 'room-2' }],
          })}
        />
      );

      expect(onCloseDetail).not.toHaveBeenCalled();
    });
  });

  describe('closing from the bar', () => {
    it('asks the host once per open classroom, also on a double tap', () => {
      const onCloseDetail = vi.fn();
      const open = { openClassroomId: 'room-1', onCloseDetail };
      const { rerender } = render(<Harness {...options(open)} />);

      fireEvent.click(back());
      fireEvent.click(back());
      rerender(<Harness {...options(open)} />);
      fireEvent.click(back());

      expect(onCloseDetail).toHaveBeenCalledTimes(1);
      expect(screen.getByText('detail screen')).toBeInTheDocument();

      rerender(<Harness {...options({ openClassroomId: null, onCloseDetail })} />);
      rerender(<Harness {...options(open)} />);
      fireEvent.click(back());

      expect(onCloseDetail).toHaveBeenCalledTimes(2);
    });
  });

  describe('focus and scroll below xl', () => {
    const scroller = () => screen.getByTestId('scroller');

    it('shows the top of the detail with the focus on the way back', () => {
      const { rerender } = render(<Harness {...options()} />);
      scroller().scrollTop = 300;

      fireEvent.click(card('room-2'));
      rerender(<Harness {...options({ shownClassroomId: 'room-2' })} />);

      expect(document.activeElement).toBe(back());
      expect(scroller().scrollTop).toBe(0);
    });

    it('stays at the top when the browser then restores a position for the entry', async () => {
      const { rerender } = render(<Harness {...options({ openClassroomId: null })} />);

      rerender(<Harness {...options({ openClassroomId: 'room-1' })} />);
      scroller().scrollTop = 130;
      await act(() => new Promise<void>((resolve) => requestAnimationFrame(() => resolve())));

      expect(scroller().scrollTop).toBe(0);
    });

    it('returns to the same scroll position and the classroom that was open', () => {
      const { rerender } = render(<Harness {...options()} />);
      scroller().scrollTop = 300;
      fireEvent.click(card('room-2'));
      rerender(<Harness {...options({ shownClassroomId: 'room-2' })} />);
      scroller().scrollTop = 40;

      fireEvent.click(back());

      expect(scroller().scrollTop).toBe(300);
      expect(document.activeElement).toBe(card('room-2'));
    });

    it('keeps the list position for a screen change decided by the host', () => {
      const { rerender } = render(<Harness {...options({ openClassroomId: null })} />);
      act(() => {
        scroller().scrollTop = 120;
        fireEvent.scroll(scroller());
      });

      rerender(<Harness {...options({ openClassroomId: 'room-1' })} />);
      expect(scroller().scrollTop).toBe(0);
      rerender(<Harness {...options({ openClassroomId: null })} />);

      expect(scroller().scrollTop).toBe(120);
      expect(document.activeElement).toBe(card('room-1'));
    });

    it('focuses the list heading when the classroom that was open is gone', () => {
      const { rerender } = render(<Harness {...options()} />);
      fireEvent.click(card('room-1'));

      rerender(
        <Harness
          {...options({
            shownClassroomId: 'room-2',
            loadedClassrooms: [{ id: 'room-2' }],
            cards: ['room-2'],
          })}
        />
      );

      expect(document.activeElement).toBe(screen.getByRole('heading', { name: 'Classrooms' }));
    });

    it('moves the focus again when another classroom is opened from a detail', () => {
      const { rerender } = render(<Harness {...options({ requestedClassroomId: 'room-1' })} />);
      card('room-1').focus();
      scroller().scrollTop = 200;

      rerender(
        <Harness {...options({ requestedClassroomId: 'room-2', shownClassroomId: 'room-2' })} />
      );

      expect(document.activeElement).toBe(back());
      expect(scroller().scrollTop).toBe(0);
    });

    it('leaves focus and scroll alone when both panes are shown', () => {
      vi.stubGlobal('matchMedia', (query: string) => ({ matches: query === '(min-width: 80rem)' }));
      const { rerender } = render(<Harness {...options()} />);
      scroller().scrollTop = 300;
      card('room-2').focus();

      fireEvent.click(card('room-2'));
      rerender(<Harness {...options({ shownClassroomId: 'room-2' })} />);

      expect(document.activeElement).toBe(card('room-2'));
      expect(scroller().scrollTop).toBe(300);
    });
  });
});
