import type { ApprovalDuration } from '@openpath/shared/schemas';
import { useT } from '../../i18n/product-i18n';

const DURATION_OPTIONS: readonly {
  value: ApprovalDuration;
  labelKey:
    | 'domainRequests.dialogs.duration.permanent'
    | 'domainRequests.dialogs.duration.class'
    | 'domainRequests.dialogs.duration.oneHour'
    | 'domainRequests.dialogs.duration.twoHours'
    | 'domainRequests.dialogs.duration.endOfDay';
}[] = [
  // Shortest first; dialogs open on a temporary option, permanent is opt-in.
  { value: 'class', labelKey: 'domainRequests.dialogs.duration.class' },
  { value: '1h', labelKey: 'domainRequests.dialogs.duration.oneHour' },
  { value: '2h', labelKey: 'domainRequests.dialogs.duration.twoHours' },
  { value: 'end_of_day', labelKey: 'domainRequests.dialogs.duration.endOfDay' },
  { value: 'permanent', labelKey: 'domainRequests.dialogs.duration.permanent' },
];

interface DurationOptionsProps {
  value: ApprovalDuration;
  classDurationAvailable: boolean;
  /** Lifting a block cannot be temporary. */
  permanentOnly?: boolean;
  onChange: (value: ApprovalDuration) => void;
}

export function DurationOptions({
  value,
  classDurationAvailable,
  permanentOnly = false,
  onChange,
}: DurationOptionsProps) {
  const t = useT();

  return (
    <fieldset className="space-y-2">
      <legend className="text-sm font-medium text-slate-700">
        {t('domainRequests.dialogs.approvalDuration')}
      </legend>
      {DURATION_OPTIONS.map((option) => {
        if (option.value === 'class' && !classDurationAvailable) return null;
        return (
          <label
            key={option.value}
            className="flex min-h-11 sm:min-h-0 touch:min-h-11 items-center gap-2 text-sm text-slate-700"
          >
            <input
              type="radio"
              name="approval-duration"
              value={option.value}
              checked={value === option.value}
              disabled={permanentOnly && option.value !== 'permanent'}
              onChange={() => onChange(option.value)}
            />
            <span>{t(option.labelKey)}</span>
          </label>
        );
      })}
      {permanentOnly ? (
        <p className="text-xs text-slate-500">{t('domainRequests.dialogs.unblockPermanentHint')}</p>
      ) : null}
    </fieldset>
  );
}
