import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';

/** From this width the list and the detail are shown side by side. */
const SIDE_BY_SIDE_QUERY = '(min-width: 80rem)';

interface UseClassroomScreensOptions {
  requestedClassroomId: string | null;
  detailOpen?: boolean;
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
  requestedClassroomId,
  detailOpen,
  onOpenClassroom,
  onCloseDetail,
  shownClassroomId,
  loadedClassrooms,
}: UseClassroomScreensOptions) {
  const [ownDetailOpen, setOwnDetailOpen] = useState(requestedClassroomId !== null);
  // The classroom the user or the host asked for; `null` for the automatic selection.
  const [openId, setOpenId] = useState(requestedClassroomId);
  const [seenRequest, setSeenRequest] = useState(requestedClassroomId);
  if (seenRequest !== requestedClassroomId) {
    setSeenRequest(requestedClassroomId);
    if (requestedClassroomId !== null) {
      setOpenId(requestedClassroomId);
      setOwnDetailOpen(true);
    }
  }

  const wantsDetail = detailOpen ?? ownDetailOpen;
  // Another classroom is never shown in the place of the one that was asked for.
  const showDetail =
    wantsDetail && shownClassroomId !== null && (openId === null || openId === shownClassroomId);
  const openedId = showDetail ? shownClassroomId : null;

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
    setOpenId(classroomId);
    setOwnDetailOpen(true);
    onOpenClassroom?.(classroomId);
  };

  const closeDetail = useCallback(() => {
    setOpenId(null);
    setOwnDetailOpen(false);
    onCloseDetail?.();
  }, [onCloseDetail]);

  const isMissing =
    wantsDetail &&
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
    const target = card ?? root.querySelector<HTMLElement>('[data-classroom-search]');
    target?.focus({ preventScroll: positions !== null });
  }, [openedId]);

  return { showDetail, openClassroom, closeDetail, rootRef, backButtonRef };
}
