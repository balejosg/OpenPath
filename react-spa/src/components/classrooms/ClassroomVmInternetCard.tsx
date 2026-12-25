import React, { useCallback, useEffect, useId, useRef, useState } from 'react';
import type { ClassroomVmInternetStatus } from '@openpath/shared';
import type { ApprovalDuration } from '@openpath/shared/schemas';

import { useOpenPathI18n, type ProductI18nKey, type ProductT } from '../../i18n/product-i18n';
import { APPROVAL_DURATIONS } from '../../lib/approval-duration';
import { trpc } from '../../lib/trpc';
import { Button } from '../ui/Button';
import { ConfirmDialog } from '../ui/ConfirmDialog';
import { formatMachineName } from '../../lib/machine-name';

type VmInternetDuration = Exclude<ApprovalDuration, 'permanent'>;

export interface ClassroomVmInternetClient {
  getVmInternet(input: { classroomId: string }): Promise<ClassroomVmInternetStatus>;
  allowVmInternet(input: {
    classroomId: string;
    duration: VmInternetDuration;
  }): Promise<ClassroomVmInternetStatus>;
  blockVmInternet(input: { classroomId: string }): Promise<ClassroomVmInternetStatus>;
  setVmInternetDefault(input: {
    classroomId: string;
    blocked: boolean;
  }): Promise<ClassroomVmInternetStatus>;
}

export const defaultClassroomVmInternetClient: ClassroomVmInternetClient = {
  getVmInternet: (input) => trpc.classrooms.getVmInternet.query(input),
  allowVmInternet: (input) => trpc.classrooms.allowVmInternet.mutate(input),
  blockVmInternet: (input) => trpc.classrooms.blockVmInternet.mutate(input),
  setVmInternetDefault: (input) => trpc.classrooms.setVmInternetDefault.mutate(input),
};

export interface ClassroomVmInternetCardProps {
  classroomId: string;
  admin: boolean;
  client?: ClassroomVmInternetClient;
  onStatusChange?: (status: ClassroomVmInternetStatus | null) => void;
}

export function getClassroomVmInternetStateLine(
  current: ClassroomVmInternetStatus,
  locale: string,
  t: ProductT
): string {
  if (!current.blockedByDefault) return t('classroomVmInternet.state.always');
  const { allowedUntil } = current;
  if (allowedUntil !== null && Date.parse(allowedUntil) > Date.now()) {
    const until = new Date(allowedUntil);
    const time = until.toLocaleTimeString(locale, {
      hour: '2-digit',
      minute: '2-digit',
      hourCycle: 'h23',
    });
    return until.toDateString() === new Date().toDateString()
      ? t('classroomVmInternet.state.until', { time })
      : t('classroomVmInternet.state.untilDate', {
          time,
          date: until.toLocaleDateString(locale, { day: 'numeric', month: 'short' }),
        });
  }
  if (!current.classActive) return t('classroomVmInternet.state.noClass');
  const { total, blocked, withoutVirtualBox } = current.machines;
  // Agents that predate this control never confirm: do not present the order as done.
  return blocked + withoutVirtualBox >= total
    ? t('classroomVmInternet.state.blocked')
    : t('classroomVmInternet.state.blockRequested');
}

const REFRESH_INTERVAL_MS = 30_000;
const MAX_TIMER_DELAY_MS = 2_147_483_647;

const DURATION_LABEL_KEYS: Record<VmInternetDuration, ProductI18nKey> = {
  class: 'domainRequests.dialogs.duration.class',
  '1h': 'domainRequests.dialogs.duration.oneHour',
  '2h': 'domainRequests.dialogs.duration.twoHours',
  end_of_day: 'domainRequests.dialogs.duration.endOfDay',
};

const DURATIONS = APPROVAL_DURATIONS.filter(
  (duration): duration is VmInternetDuration => duration !== 'permanent'
);

/** Each classroom gets its own instance, so a late answer can never cross over to another one. */
export default function ClassroomVmInternetCard(
  props: ClassroomVmInternetCardProps
): React.ReactElement {
  return <VmInternetCardContent key={props.classroomId} {...props} />;
}

function VmInternetCardContent({
  classroomId,
  admin,
  client = defaultClassroomVmInternetClient,
  onStatusChange,
}: ClassroomVmInternetCardProps): React.ReactElement {
  const { locale, t } = useOpenPathI18n();
  const titleId = useId();
  const classEndHintId = useId();
  const [status, setStatus] = useState<ClassroomVmInternetStatus | null>(null);
  const [loadFailed, setLoadFailed] = useState(false);
  const [busy, setBusy] = useState(false);
  const [actionError, setActionError] = useState<ProductI18nKey | null>(null);
  const [durationsOpen, setDurationsOpen] = useState(false);
  const [confirmAlways, setConfirmAlways] = useState(false);
  const [, setExpiryTick] = useState(0);
  // An answer is applied only if it is newer than what is already on screen.
  const issuedSeqRef = useRef(0);
  const appliedSeqRef = useRef(0);
  const onStatusChangeRef = useRef(onStatusChange);
  onStatusChangeRef.current = onStatusChange;

  const reload = useCallback(async () => {
    const seq = ++issuedSeqRef.current;
    try {
      const next = await client.getVmInternet({ classroomId });
      if (seq <= appliedSeqRef.current) return;
      appliedSeqRef.current = seq;
      setStatus(next);
      onStatusChangeRef.current?.(next);
      setLoadFailed(false);
    } catch {
      if (seq <= appliedSeqRef.current) return;
      appliedSeqRef.current = seq;
      setLoadFailed(true);
    }
  }, [classroomId, client]);

  useEffect(() => {
    void reload();
    const reloadIfVisible = () => {
      if (document.visibilityState === 'visible') void reload();
    };
    const interval = window.setInterval(reloadIfVisible, REFRESH_INTERVAL_MS);
    document.addEventListener('visibilitychange', reloadIfVisible);
    return () => {
      window.clearInterval(interval);
      document.removeEventListener('visibilitychange', reloadIfVisible);
    };
  }, [reload]);

  const allowedUntil = status?.allowedUntil ?? null;

  useEffect(() => {
    if (allowedUntil === null) return;
    const remaining = Date.parse(allowedUntil) - Date.now();
    if (remaining <= 0) return;
    const timer = window.setTimeout(
      () => {
        setExpiryTick((tick) => tick + 1);
        void reload();
      },
      Math.min(remaining + 100, MAX_TIMER_DELAY_MS)
    );
    return () => window.clearTimeout(timer);
  }, [allowedUntil, reload]);

  const runAction = async (action: () => Promise<ClassroomVmInternetStatus>) => {
    if (busy) return;
    setBusy(true);
    setActionError(null);
    try {
      const next = await action();
      // Whatever was requested before this answer is older than it.
      appliedSeqRef.current = issuedSeqRef.current;
      setStatus(next);
      onStatusChangeRef.current?.(next);
      setLoadFailed(false);
      setDurationsOpen(false);
      setConfirmAlways(false);
    } catch (error) {
      appliedSeqRef.current = issuedSeqRef.current;
      setActionError(
        error instanceof Error && error.message.includes('CLASS_DURATION_UNAVAILABLE')
          ? 'classroomVmInternet.classUnavailable'
          : 'classroomVmInternet.actionError'
      );
    } finally {
      setBusy(false);
      void reload();
    }
  };

  const setDefault = (blocked: boolean) =>
    runAction(() => client.setVmInternetDefault({ classroomId, blocked }));

  const activeUntil = allowedUntil !== null && Date.parse(allowedUntil) > Date.now();

  const stateLine = (current: ClassroomVmInternetStatus): string =>
    getClassroomVmInternetStateLine(current, locale, t);

  const machineLines = (current: ClassroomVmInternetStatus): React.ReactNode => {
    const { machines, classActive, blockedByDefault } = current;
    if (machines.total === 0) return null;
    const expectCut = blockedByDefault && !activeUntil && classActive;
    const withVirtualBox = machines.total - machines.withoutVirtualBox;
    // Computers still reporting the opposite have not applied the change yet.
    const unconfirmed = machines.unconfirmed + (expectCut ? machines.allowed : machines.blocked);
    const form = withVirtualBox === 1 ? 'Singular' : 'Plural';
    return (
      <div className="mt-2 space-y-1 text-sm text-slate-600">
        {withVirtualBox > 0 ? (
          <p>
            {t(`classroomVmInternet.machines.${expectCut ? 'cut' : 'allowed'}${form}`, {
              done: expectCut ? machines.blocked : machines.allowed,
              total: withVirtualBox,
            })}
            {unconfirmed > 0
              ? t('classroomVmInternet.machines.unconfirmed', { count: unconfirmed })
              : ''}
            .
          </p>
        ) : null}
        {machines.withoutVirtualBox > 0 ? (
          <p>
            {t(
              `classroomVmInternet.machines.withoutVirtualBox${machines.withoutVirtualBox === 1 ? 'Singular' : 'Plural'}`,
              { count: machines.withoutVirtualBox }
            )}
          </p>
        ) : null}
        {machines.pending.length > 0 ? (
          <p className="break-words text-amber-700">
            {t(
              `classroomVmInternet.machines.pending${machines.pending.length === 1 ? 'Singular' : 'Plural'}`,
              { hostnames: machines.pending.map(formatMachineName).join(', ') }
            )}
          </p>
        ) : null}
        {machines.failed.length > 0 ? (
          <p className="break-words text-red-600">
            {t('classroomVmInternet.machines.failed', {
              hostnames: machines.failed.map(formatMachineName).join(', '),
            })}
          </p>
        ) : null}
      </div>
    );
  };

  const durationButtons = (current: ClassroomVmInternetStatus) => (
    <div className="space-y-2">
      <div
        role="group"
        aria-label={t('classroomVmInternet.durations')}
        className="flex flex-wrap gap-2"
      >
        {DURATIONS.map((duration) => {
          const unavailable = duration === 'class' && !current.classEndAvailable;
          return (
            <Button
              key={duration}
              size="sm"
              variant="outline"
              disabled={busy || unavailable}
              aria-describedby={unavailable ? classEndHintId : undefined}
              onClick={() =>
                void runAction(() => client.allowVmInternet({ classroomId, duration }))
              }
            >
              {t(DURATION_LABEL_KEYS[duration])}
            </Button>
          );
        })}
      </div>
      {!current.classEndAvailable ? (
        <p id={classEndHintId} className="text-xs text-slate-500">
          {t('classroomVmInternet.classEndHint', { option: t(DURATION_LABEL_KEYS.class) })}
        </p>
      ) : null}
    </div>
  );

  return (
    <section
      data-testid="classroom-vm-internet-card"
      aria-labelledby={titleId}
      className="rounded-lg border border-slate-200 bg-white p-4 shadow-sm"
    >
      <h3 id={titleId} className="text-base font-semibold text-slate-900">
        {t('classroomVmInternet.title')}
      </h3>

      {status === null ? (
        loadFailed ? (
          <div className="mt-3 flex flex-wrap items-center gap-3">
            <p className="text-sm text-red-600" role="alert">
              {t('classroomVmInternet.error')}
            </p>
            <Button size="sm" variant="outline" onClick={() => void reload()}>
              {t('common.retry')}
            </Button>
          </div>
        ) : (
          <p className="mt-3 text-sm text-slate-500">{t('classroomVmInternet.loading')}</p>
        )
      ) : (
        <>
          <p className="mt-3 text-sm font-medium text-slate-900">{stateLine(status)}</p>
          {machineLines(status)}
          {loadFailed ? (
            <p className="mt-2 text-xs text-amber-700" role="status">
              {t('classroomVmInternet.stale')}
            </p>
          ) : null}

          {status.blockedByDefault ? (
            <div className="mt-3 space-y-2">
              <div className="flex flex-wrap gap-2">
                {activeUntil ? (
                  <Button
                    size="sm"
                    disabled={busy}
                    onClick={() => void runAction(() => client.blockVmInternet({ classroomId }))}
                  >
                    {t('classroomVmInternet.action.cutNow')}
                  </Button>
                ) : null}
                <Button
                  size="sm"
                  variant={activeUntil ? 'outline' : 'primary'}
                  disabled={busy}
                  aria-expanded={durationsOpen}
                  onClick={() => setDurationsOpen((open) => !open)}
                >
                  {t(
                    activeUntil
                      ? 'classroomVmInternet.action.changeDuration'
                      : 'classroomVmInternet.action.allow'
                  )}
                </Button>
              </div>
              {durationsOpen ? durationButtons(status) : null}
            </div>
          ) : null}

          <p className="mt-3 text-xs text-slate-500">{t('classroomVmInternet.usbHelp')}</p>

          {actionError && !confirmAlways ? (
            <p className="mt-3 text-sm text-red-600" role="alert">
              {t(actionError)}
            </p>
          ) : null}

          {admin ? (
            <div className="mt-4 flex flex-wrap items-center gap-2 border-t border-slate-200 pt-3">
              <span className="text-sm text-slate-700" aria-hidden="true">
                {t('classroomVmInternet.default.label')}
              </span>
              <div
                role="group"
                aria-label={t('classroomVmInternet.default.label')}
                className="flex gap-2"
              >
                <Button
                  size="sm"
                  variant={status.blockedByDefault ? 'secondary' : 'outline'}
                  aria-pressed={status.blockedByDefault}
                  className={status.blockedByDefault ? 'border border-slate-500 font-semibold' : ''}
                  disabled={busy}
                  onClick={() => {
                    if (!status.blockedByDefault) void setDefault(true);
                  }}
                >
                  {t('classroomVmInternet.default.blocked')}
                </Button>
                <Button
                  size="sm"
                  variant={status.blockedByDefault ? 'outline' : 'secondary'}
                  aria-pressed={!status.blockedByDefault}
                  className={
                    !status.blockedByDefault ? 'border border-slate-500 font-semibold' : ''
                  }
                  disabled={busy}
                  onClick={() => {
                    if (!status.blockedByDefault) return;
                    setActionError(null);
                    setConfirmAlways(true);
                  }}
                >
                  {t('classroomVmInternet.default.allowed')}
                </Button>
              </div>
            </div>
          ) : null}
        </>
      )}

      <ConfirmDialog
        isOpen={confirmAlways}
        title={t('classroomVmInternet.confirm.title')}
        confirmLabel={t('classroomVmInternet.confirm.action')}
        isLoading={busy}
        errorMessage={actionError ? t(actionError) : undefined}
        onClose={() => {
          setConfirmAlways(false);
          setActionError(null);
        }}
        onConfirm={() => setDefault(false)}
      >
        <p className="text-sm text-slate-700">{t('classroomVmInternet.confirm.body')}</p>
      </ConfirmDialog>
    </section>
  );
}
