import React, { useMemo } from 'react';
import { cn } from '../../lib/utils';
import { isGroupEnabled, type GroupLike } from './GroupLabel';
import { useT } from '../../i18n/product-i18n';
import { getGroupLabel, partitionGroupsByOwnership } from '../../lib/groups';
import { getCurrentUser, isAdmin } from '../../lib/auth';

type InactiveBehavior = 'hide' | 'disable';

interface SelectOptionItem {
  value: string;
  label: string;
  disabled?: boolean;
}

export interface GroupSelectProps {
  id: string;
  value: string;
  onChange: (next: string) => void;
  groups: readonly GroupLike[];

  includeNoneOption?: boolean;
  noneLabel?: string;
  extraOptions?: readonly { value: string; label: string }[];

  inactiveBehavior?: InactiveBehavior;

  unknownValueLabel?: string;
  unknownValueDisabled?: boolean;

  emptyLabel?: string;

  groupByOwnership?: boolean;
  currentUserId?: string | null;

  disabled?: boolean;
  className?: string;
}

export const GroupSelect: React.FC<GroupSelectProps> = ({
  id,
  value,
  onChange,
  groups,
  includeNoneOption = true,
  noneLabel,
  extraOptions,
  inactiveBehavior = 'hide',
  unknownValueLabel,
  unknownValueDisabled = true,
  emptyLabel,
  groupByOwnership = true,
  currentUserId,
  disabled,
  className,
}) => {
  const t = useT();
  const resolvedNoneLabel = noneLabel ?? t('groups.select.noneLabel');
  const resolvedEmptyLabel = emptyLabel ?? t('groups.select.emptyLabel');
  const resolvedCurrentUserId =
    currentUserId !== undefined ? currentUserId : (getCurrentUser()?.id ?? null);
  const shouldGroupByOwnership =
    groupByOwnership && isAdmin() && resolvedCurrentUserId !== null && resolvedCurrentUserId !== '';

  const { baseOptions, filteredGroups } = useMemo(() => {
    const groupIds = new Set(groups.map((g) => g.id));
    const opts: SelectOptionItem[] = [];

    if (includeNoneOption) {
      opts.push({ value: '', label: resolvedNoneLabel });
    }

    if (extraOptions) {
      opts.push(...extraOptions.map((option) => ({ value: option.value, label: option.label })));
    }

    if (
      value &&
      value !== '' &&
      !groupIds.has(value) &&
      !extraOptions?.some((o) => o.value === value)
    ) {
      opts.push({
        value,
        label: unknownValueLabel ?? value,
        disabled: unknownValueDisabled,
      });
    }

    const filtered =
      inactiveBehavior === 'hide' ? groups.filter((g) => isGroupEnabled(g)) : [...groups];

    return { baseOptions: opts, filteredGroups: filtered };
  }, [
    groups,
    includeNoneOption,
    extraOptions,
    resolvedNoneLabel,
    inactiveBehavior,
    value,
    unknownValueLabel,
    unknownValueDisabled,
  ]);

  const toGroupOption = (group: GroupLike): SelectOptionItem => {
    const enabled = isGroupEnabled(group);
    const base = getGroupLabel(group);
    return {
      value: group.id,
      label:
        !enabled && inactiveBehavior === 'disable'
          ? `${base} ${t('groups.select.inactiveSuffix')}`
          : base,
      disabled: !enabled && inactiveBehavior === 'disable',
    };
  };

  if (!includeNoneOption && filteredGroups.length === 0) {
    return (
      <select
        id={id}
        value={value}
        onChange={(e) => onChange(e.target.value)}
        disabled={disabled}
        className={cn(className)}
      >
        {baseOptions.map((o) => (
          <option key={o.value !== '' ? o.value : o.label} value={o.value} disabled={o.disabled}>
            {o.label}
          </option>
        ))}
        <option value="" disabled>
          {resolvedEmptyLabel}
        </option>
      </select>
    );
  }

  const { ownGroups, otherGroups } = shouldGroupByOwnership
    ? partitionGroupsByOwnership(filteredGroups, resolvedCurrentUserId)
    : { ownGroups: [], otherGroups: filteredGroups };
  const renderOwnershipGroups =
    shouldGroupByOwnership && ownGroups.length > 0 && otherGroups.length > 0;

  return (
    <select
      id={id}
      value={value}
      onChange={(e) => onChange(e.target.value)}
      disabled={disabled}
      className={cn(className)}
    >
      {baseOptions.map((o) => (
        <option key={o.value !== '' ? o.value : o.label} value={o.value} disabled={o.disabled}>
          {o.label}
        </option>
      ))}
      {renderOwnershipGroups ? (
        <>
          <optgroup label={t('groups.select.myGroups')}>
            {ownGroups.map((group) => {
              const option = toGroupOption(group);
              return (
                <option key={option.value} value={option.value} disabled={option.disabled}>
                  {option.label}
                </option>
              );
            })}
          </optgroup>
          <optgroup label={t('groups.select.otherGroups')}>
            {otherGroups.map((group) => {
              const option = toGroupOption(group);
              return (
                <option key={option.value} value={option.value} disabled={option.disabled}>
                  {option.label}
                </option>
              );
            })}
          </optgroup>
        </>
      ) : (
        filteredGroups.map((group) => {
          const option = toGroupOption(group);
          return (
            <option key={option.value} value={option.value} disabled={option.disabled}>
              {option.label}
            </option>
          );
        })
      )}
    </select>
  );
};
