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

    it('follows the host when it says which screen shows', () => {
      const { rerender } = render(<Harness {...options({ detailOpen: false })} />);

      fireEvent.click(card('room-1'));
      expect(screen.getByText('list screen')).toBeInTheDocument();

      rerender(<Harness {...options({ detailOpen: true })} />);
      expect(screen.getByText('detail screen')).toBeInTheDocument();
    });

    it('stays on the list while there is no classroom to show', () => {
      render(
        <Harness
          {...options({ detailOpen: true, shownClassroomId: null, loadedClassrooms: null })}
        />
      );

      expect(screen.getByText('list screen')).toBeInTheDocument();
    });
  });

  describe('a classroom that is not in the list', () => {
    const missing = { requestedClassroomId: 'gone', detailOpen: true };

    it('closes the detail once the list is loaded, and only once', () => {
      const onCloseDetail = vi.fn();
      const props = { ...missing, onCloseDetail, shownClassroomId: null };
      const { rerender } = render(<Harness {...options({ ...props, loadedClassrooms: null })} />);
      rerender(
        <Harness {...options({ ...props, requestedClassroomId: null, loadedClassrooms: null })} />
      );
      expect(onCloseDetail).not.toHaveBeenCalled();

      rerender(<Harness {...options({ ...props, requestedClassroomId: null })} />);
      rerender(
        <Harness {...options({ ...props, requestedClassroomId: null, loadedClassrooms: [] })} />
      );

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
        <Harness
          {...options({ onCloseDetail, requestedClassroomId: 'room-1', detailOpen: true })}
        />
      );

      rerender(<Harness {...options({ onCloseDetail, detailOpen: false })} />);
      rerender(
        <Harness
          {...options({
            onCloseDetail,
            detailOpen: false,
            shownClassroomId: 'room-2',
            loadedClassrooms: [{ id: 'room-2' }],
          })}
        />
      );

      expect(onCloseDetail).not.toHaveBeenCalled();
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
      const { rerender } = render(<Harness {...options({ detailOpen: false })} />);

      rerender(<Harness {...options({ detailOpen: true })} />);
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
      const { rerender } = render(<Harness {...options({ detailOpen: false })} />);
      act(() => {
        scroller().scrollTop = 120;
        fireEvent.scroll(scroller());
      });

      rerender(<Harness {...options({ detailOpen: true })} />);
      expect(scroller().scrollTop).toBe(0);
      rerender(<Harness {...options({ detailOpen: false })} />);

      expect(scroller().scrollTop).toBe(120);
      expect(document.activeElement).toBe(card('room-1'));
    });

    it('focuses the search field when the classroom that was open is gone', () => {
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

      expect(document.activeElement).toBe(screen.getByRole('textbox', { name: 'search' }));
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
