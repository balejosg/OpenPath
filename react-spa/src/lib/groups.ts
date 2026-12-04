import { normalizeActiveInactiveStatus } from './status';

export interface GroupEnabledLike {
  enabled?: boolean | number | null;
  status?: string | null;
}

export function isGroupEnabledLike(group: GroupEnabledLike): boolean {
  const enabledValue = group.enabled;

  if (typeof enabledValue === 'boolean') return enabledValue;
  if (typeof enabledValue === 'number') return enabledValue === 1;

  const normalized = normalizeActiveInactiveStatus(group.status);
  if (normalized === 'Active') return true;
  if (normalized === 'Inactive') return false;

  return true;
}

export interface GroupNameLike {
  name: string;
  displayName?: string | null;
}

/**
 * Human label for a group in selectors and badges. `name` is what users type as
 * the group's name; `displayName` holds the free-text description entered in the
 * group form, so it is only a fallback when no name is available.
 */
export function getGroupLabel(group: GroupNameLike): string {
  if (group.name !== '') return group.name;
  return group.displayName ?? '';
}
