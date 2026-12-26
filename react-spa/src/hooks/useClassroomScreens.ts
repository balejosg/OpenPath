import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';

/** From this width the list and the detail are shown side by side. */
const SIDE_BY_SIDE_QUERY = '(min-width: 80rem)';

interface UseClassroomScreensOptions {
  /** The classroom whose detail is open; `undefined` when the view keeps this itself. */
  openClassroomId: string | null | undefined;
  requestedClassroomId: string | null;
  onOpenClassroom?: (classroomId: string) => void;
  onCloseDetail?: () => void;
  shownClassroomId: string | null;
  /** `null` while the list cannot tell whether a classroom exists. */
  loadedClassrooms: readonly { id: string }[] | null;
}

type ScrollPositions = [element: Element, scrollTop: number][];

function scrollChain(element: Element): Element[] {
  const chain: Element[] = [];
  for (let node: Element | null = element; node; node = node.parentElement) {
    chain.push(node);
  }
  return chain;
}

function isSideBySide(): boolean {
  // Not every DOM environment that renders this view implements matchMedia.
  return typeof window.matchMedia === 'function' && window.matchMedia(SIDE_BY_SIDE_QUERY).matches;
}

/**
 * List and detail as two screens below `xl`: which one shows, and where focus and scroll
 * go when it changes.
 */
export function useClassroomScreens({
  openClassroomId,
  requestedClassroomId,
  onOpenClassroom,
  onCloseDetail,
  shownClassroomId,
  loadedClassrooms,
}: UseClassroomScreensOptions) {
  const [ownOpenId, setOwnOpenId] = useState(requestedClassroomId);
  const [seenRequest, setSeenRequest] = useState(requestedClassroomId);
  if (seenRequest !== requestedClassroomId) {
    setSeenRequest(requestedClassroomId);
    if (requestedClassroomId !== null) setOwnOpenId(requestedClassroomId);
  }

  const openId = openClassroomId === undefined ? ownOpenId : openClassroomId;
  // Another classroom is never shown in the place of the open one.
  const showDetail = openId !== null && openId === shownClassroomId;
  const openedId = showDetail ? openId : null;

  const rootRef = useRef<HTMLDivElement>(null);
  const backButtonRef = useRef<HTMLButtonElement>(null);
  const listPositionsRef = useRef<ScrollPositions | null>(null);
  const previousOpenedIdRef = useRef<string | null>(null);

  const rememberListPositions = useCallback(() => {
    if (!rootRef.current) return;
    listPositionsRef.current = scrollChain(rootRef.current).map((node) => [node, node.scrollTop]);
  }, []);

  const openClassroom = (classroomId: string) => {
    if (openedId === null) rememberListPositions();
    setOwnOpenId(classroomId);
    onOpenClassroom?.(classroomId);
  };

  // A host may apply the change later, so it is asked only once per open classroom.
  const closingIdRef = useRef<string | null>(null);
  useLayoutEffect(() => {
    closingIdRef.current = null;
  }, [openId]);
  const closeDetail = useCallback(() => {
    if (openId === null || closingIdRef.current === openId) return;
    closingIdRef.current = openId;
    setOwnOpenId(null);
    onCloseDetail?.();
  }, [openId, onCloseDetail]);

  const isMissing =
    openId !== null &&
    loadedClassrooms !== null &&
    !loadedClassrooms.some((classroom) => classroom.id === openId);
  useEffect(() => {
    if (isMissing) closeDetail();
  }, [isMissing, closeDetail]);

  // The host can also change screens (Back, a link), so follow the list while it shows.
  useLayoutEffect(() => {
    if (openedId !== null) return;
    window.addEventListener('scroll', rememberListPositions, true);
    return () => window.removeEventListener('scroll', rememberListPositions, true);
  }, [openedId, rememberListPositions]);

  useLayoutEffect(() => {
    const previousId = previousOpenedIdRef.current;
    previousOpenedIdRef.current = openedId;
    const root = rootRef.current;
    if (previousId === openedId || !root || isSideBySide()) return;

    if (openedId !== null) {
      const showTop = () => {
        for (const node of scrollChain(root)) node.scrollTop = 0;
      };
      showTop();
      // Going Forward, the browser restores its saved position after the host has rendered.
      const frame = requestAnimationFrame(showTop);
      backButtonRef.current?.focus({ preventScroll: true });
      return () => cancelAnimationFrame(frame);
    }

    const positions = listPositionsRef.current;
    for (const [node, scrollTop] of positions ?? []) node.scrollTop = scrollTop;
    const card = Array.from(root.querySelectorAll<HTMLElement>('[data-classroom-id]')).find(
      (element) => element.dataset.classroomId === previousId
    );
    // Not the search field: focusing it opens the keyboard of a phone.
    const target = card ?? root.querySelector<HTMLElement>('[data-classroom-list-heading]');
    target?.focus({ preventScroll: positions !== null });
  }, [openedId]);

  return { openId, showDetail, openClassroom, closeDetail, rootRef, backButtonRef };
}
