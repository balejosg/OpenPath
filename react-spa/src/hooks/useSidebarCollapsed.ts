import { useCallback, useState } from 'react';

const STORAGE_KEY = 'openpath.sidebarCollapsed';

function readStored(): boolean {
  try {
    return window.localStorage.getItem(STORAGE_KEY) === 'true';
  } catch {
    return false;
  }
}

export function useSidebarCollapsed() {
  const [collapsed, setCollapsed] = useState(readStored);

  const toggleCollapsed = useCallback(() => {
    setCollapsed((current) => {
      const next = !current;
      try {
        window.localStorage.setItem(STORAGE_KEY, String(next));
      } catch {
        // Remembering the sidebar state is best-effort.
      }
      return next;
    });
  }, []);

  return { collapsed, toggleCollapsed };
}
