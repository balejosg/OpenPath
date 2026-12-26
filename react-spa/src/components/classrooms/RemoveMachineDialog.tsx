import { useState } from 'react';
import { X } from 'lucide-react';
import { useOpenPathI18n } from '../../i18n/product-i18n';
import { formatMachineName } from '../../lib/machine-name';

const UNINSTALL_RECENCY_MS = 7 * 24 * 60 * 60 * 1000;

type RemovalChoice = 'uninstall' | 'forget';

interface RemoveMachineDialogProps {
  machine: { id: string; hostname: string; lastSeen: string | null };
  busy: boolean;
  // Forces the forget option (used when an uninstall is already underway).
  forceForget?: boolean;
  onRequestDecommission: (machineId: string) => void | Promise<void>;
  onForgetMachine: (machineId: string) => void | Promise<void>;
  onClose: () => void;
}

function defaultChoice(lastSeen: string | null): RemovalChoice {
  if (!lastSeen) return 'forget';
  const age = Date.now() - new Date(lastSeen).getTime();
  return Number.isFinite(age) && age < UNINSTALL_RECENCY_MS ? 'uninstall' : 'forget';
}

export default function RemoveMachineDialog({
  machine,
  busy,
  forceForget = false,
  onRequestDecommission,
  onForgetMachine,
  onClose,
}: RemoveMachineDialogProps) {
  const { locale, t } = useOpenPathI18n();
  const [choice, setChoice] = useState<RemovalChoice>(() =>
    forceForget ? 'forget' : defaultChoice(machine.lastSeen)
  );

  const confirm = () => {
    if (!forceForget && choice === 'uninstall') {
      void onRequestDecommission(machine.id);
    } else {
      void onForgetMachine(machine.id);
    }
    onClose();
  };

  const lastSeenLabel = machine.lastSeen
    ? t('classrooms.machines.removal.lastSeen', {
        date: new Date(machine.lastSeen).toLocaleString(locale),
      })
    : t('classrooms.machines.removal.neverSeen');

  const options: { value: RemovalChoice; label: string; hint: string }[] = [
    {
      value: 'uninstall',
      label: t('classrooms.machines.removal.uninstall'),
      hint: t('classrooms.machines.removal.uninstallHint'),
    },
    {
      value: 'forget',
      label: t('classrooms.machines.removal.forget'),
      hint: t('classrooms.machines.removal.forgetHint'),
    },
  ];

  return (
    <div className="fixed inset-0 z-50 bg-slate-900/30 flex items-center justify-center p-4">
      <div
        role="dialog"
        aria-modal="true"
        aria-label={t('classrooms.machines.removal.title')}
        className="bg-white border border-slate-200 rounded-lg shadow-xl w-full max-w-md p-5"
      >
        <div className="flex items-center justify-between mb-2">
          <h4 className="font-semibold text-slate-900">{t('classrooms.machines.removal.title')}</h4>
          <button
            type="button"
            onClick={onClose}
            className="text-slate-500 hover:text-slate-700 p-1"
            aria-label={t('classrooms.machines.close')}
          >
            <X size={18} />
          </button>
        </div>
        <p className="text-sm font-medium text-slate-900">{formatMachineName(machine.hostname)}</p>
        <p className="text-xs text-slate-500 mb-4">{lastSeenLabel}</p>

        <div className="space-y-3 mb-5">
          {options
            .filter((option) => !forceForget || option.value === 'forget')
            .map((option) => (
              <label
                key={option.value}
                className="flex touch:min-h-11 items-start gap-2 cursor-pointer"
              >
                <input
                  type="radio"
                  name="machine-removal-choice"
                  value={option.value}
                  checked={(forceForget ? 'forget' : choice) === option.value}
                  onChange={() => setChoice(option.value)}
                  className="mt-1"
                />
                <span>
                  <span className="block text-sm font-medium text-slate-900">{option.label}</span>
                  <span className="block text-xs text-slate-600">{option.hint}</span>
                </span>
              </label>
            ))}
        </div>

        <div className="flex justify-end gap-2">
          <button
            type="button"
            onClick={onClose}
            className="px-3 py-1.5 text-sm rounded-md border border-slate-300 text-slate-700 touch:min-h-11"
          >
            {t('common.cancel')}
          </button>
          <button
            type="button"
            onClick={confirm}
            disabled={busy}
            className="px-3 py-1.5 text-sm rounded-md bg-red-600 text-white disabled:opacity-50 touch:min-h-11"
          >
            {t('common.confirm')}
          </button>
        </div>
      </div>
    </div>
  );
}
