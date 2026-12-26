import { useState } from 'react';
import { CheckCircle2, X } from 'lucide-react';
import { useT } from '../../i18n/product-i18n';
import { getCurrentUser } from '../../lib/auth';
import { cn } from '../../lib/utils';

const DISMISSED_KEY_PREFIX = 'openpath.teacher.gettingStarted.dismissed';

/** Per user, because teachers often share the same browser. */
function getDismissedKey(): string {
  return `${DISMISSED_KEY_PREFIX}.${getCurrentUser()?.id ?? 'anonymous'}`;
}

function readDismissed(): boolean {
  try {
    return window.localStorage.getItem(getDismissedKey()) === 'true';
  } catch {
    return false;
  }
}

function persistDismissed(): void {
  try {
    window.localStorage.setItem(getDismissedKey(), 'true');
  } catch {
    // Storage can be unavailable; the card is still hidden for this visit.
  }
}

interface TeacherGettingStartedCardProps {
  hasGroups: boolean;
  hasFavorites: boolean;
  hasSchedules: boolean;
  hasClassrooms: boolean;
  onOpenGroups?: () => void;
  onOpenClassrooms?: () => void;
  onBookSchedule?: () => void;
}

export function TeacherGettingStartedCard({
  hasGroups,
  hasFavorites,
  hasSchedules,
  hasClassrooms,
  onOpenGroups,
  onOpenClassrooms,
  onBookSchedule,
}: TeacherGettingStartedCardProps) {
  const t = useT();
  const [dismissed, setDismissed] = useState(readDismissed);

  if (dismissed) return null;

  const steps = [
    {
      id: 'groups',
      done: hasGroups,
      title: t('teacher.gettingStarted.groups.title'),
      body: t('teacher.gettingStarted.groups.body'),
      action: t('teacher.gettingStarted.groups.action'),
      onAction: onOpenGroups,
    },
    {
      id: 'favorites',
      done: hasFavorites,
      title: t('teacher.gettingStarted.favorites.title'),
      body: t('teacher.gettingStarted.favorites.body'),
      action: t('teacher.gettingStarted.favorites.action'),
      onAction: onOpenClassrooms,
    },
    {
      id: 'schedule',
      done: hasSchedules,
      title: t('teacher.gettingStarted.schedule.title'),
      body: hasClassrooms
        ? t('teacher.gettingStarted.schedule.body')
        : t('teacher.gettingStarted.schedule.noClassrooms'),
      action: t('teacher.gettingStarted.schedule.action'),
      onAction: onBookSchedule,
    },
  ];

  return (
    <section
      data-testid="teacher-getting-started"
      aria-labelledby="teacher-getting-started-title"
      className="rounded-lg border border-blue-200 bg-blue-50/60 p-4 shadow-sm"
    >
      <div className="flex items-start justify-between gap-3">
        <div>
          <h3 id="teacher-getting-started-title" className="font-semibold text-slate-900">
            {t('teacher.gettingStarted.title')}
          </h3>
          <p className="mt-0.5 text-sm text-slate-600">{t('teacher.gettingStarted.body')}</p>
        </div>
        <button
          type="button"
          onClick={() => {
            persistDismissed();
            setDismissed(true);
          }}
          aria-label={t('teacher.gettingStarted.dismiss')}
          className="shrink-0 rounded-lg p-2 text-slate-500 hover:bg-white hover:text-slate-800"
        >
          <X size={18} />
        </button>
      </div>

      <ol className="mt-3 grid gap-3 md:grid-cols-3">
        {steps.map((step, index) => (
          <li
            key={step.id}
            data-testid={`getting-started-step-${step.id}`}
            className="flex gap-3 rounded-lg border border-slate-200 bg-white p-3"
          >
            <span
              className={cn(
                'flex h-6 w-6 shrink-0 items-center justify-center rounded-full text-xs font-semibold',
                step.done ? 'bg-green-100 text-green-700' : 'bg-blue-100 text-blue-700'
              )}
            >
              {step.done ? (
                <CheckCircle2 size={16} aria-label={t('teacher.gettingStarted.completed')} />
              ) : (
                index + 1
              )}
            </span>
            <div className="min-w-0">
              <p className="text-sm font-medium text-slate-900">{step.title}</p>
              <p className="mt-0.5 text-xs text-slate-600">{step.body}</p>
              {!step.done && step.onAction && (
                <button
                  type="button"
                  onClick={step.onAction}
                  className="mt-2 text-sm font-medium text-blue-700 hover:text-blue-900 hover:underline touch:min-h-8"
                >
                  {step.action}
                </button>
              )}
            </div>
          </li>
        ))}
      </ol>
    </section>
  );
}
