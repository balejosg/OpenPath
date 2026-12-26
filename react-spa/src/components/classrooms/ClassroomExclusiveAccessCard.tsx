import React, { useId, useState } from 'react';

import { useUsersList } from '../../hooks/useUsersList';
import { useOpenPathI18n, type ProductI18nKey } from '../../i18n/product-i18n';
import { reportError } from '../../lib/reportError';
import { trpc } from '../../lib/trpc';
import { UserRole, type User } from '../../types';
import { Button } from '../ui/Button';
import { ConfirmDialog } from '../ui/ConfirmDialog';

type DisplacedReservation = Awaited<
  ReturnType<typeof trpc.classrooms.previewExclusiveTeacher.query>
>['reservations'][number];

export interface ClassroomExclusiveAccessCardProps {
  classroomId: string;
  exclusiveAccess: boolean;
  exclusiveTeacherId: string | null;
  onChanged: () => unknown;
}

/** `teacher: null` means sharing the classroom again. */
type PendingChange = { teacher: null } | { teacher: User; reservations: DisplacedReservation[] };

const SHARED_VALUE = '';
// A classroom whose teacher left: exclusive, but with nobody to show as selected.
const ADMINS_ONLY_VALUE = 'admins-only';

function getErrorKey(error: unknown): ProductI18nKey {
  const message = error instanceof Error ? error.message : '';
  if (message.includes('EXCLUSIVE_ACCESS_UNCONFIRMED_RESERVATIONS')) {
    return 'classroomExclusive.error.reservationsChanged';
  }
  if (message.includes('EXCLUSIVE_ACCESS_NOT_A_TEACHER')) {
    return 'classroomExclusive.error.notATeacher';
  }
  return 'classroomExclusive.error.generic';
}

function formatReservation(reservation: DisplacedReservation, locale: string): string {
  const time = (value: Date) =>
    value.toLocaleTimeString(locale, { hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });

  if (reservation.recurrence === 'one_off' && reservation.startAt && reservation.endAt) {
    const start = new Date(reservation.startAt);
    const end = new Date(reservation.endAt);
    const date = (value: Date) =>
      value.toLocaleDateString(locale, { day: '2-digit', month: '2-digit', year: 'numeric' });
    const endDate = start.toDateString() === end.toDateString() ? '' : `${date(end)}, `;
    return `${date(start)}, ${time(start)}–${endDate}${time(end)}`;
  }

  // 1 January 2024 was a Monday, which is day 1 for the API.
  const weekday = new Date(Date.UTC(2024, 0, reservation.dayOfWeek ?? 1)).toLocaleDateString(
    locale,
    { weekday: 'long', timeZone: 'UTC' }
  );
  const day = weekday.charAt(0).toLocaleUpperCase(locale) + weekday.slice(1);
  return `${day}, ${reservation.startTime?.slice(0, 5) ?? ''}–${reservation.endTime?.slice(0, 5) ?? ''}`;
}

function groupByTeacher(reservations: DisplacedReservation[]) {
  const groups = new Map<string, DisplacedReservation[]>();
  for (const reservation of reservations) {
    const group = groups.get(reservation.teacherId);
    if (group) group.push(reservation);
    else groups.set(reservation.teacherId, [reservation]);
  }
  return [...groups.entries()];
}

/**
 * Admin only: it reads the admin-only user list. Each classroom gets its own
 * instance, so a late answer or an open dialog can never cross over to another one.
 */
export default function ClassroomExclusiveAccessCard(
  props: ClassroomExclusiveAccessCardProps
): React.ReactElement {
  return <ExclusiveAccessContent key={props.classroomId} {...props} />;
}

function ExclusiveAccessContent({
  classroomId,
  exclusiveAccess,
  exclusiveTeacherId,
  onChanged,
}: ClassroomExclusiveAccessCardProps): React.ReactElement {
  const { locale, t } = useOpenPathI18n();
  const selectId = useId();
  const helpId = useId();
  const { users, hasData, error: usersError, fetchUsers } = useUsersList();
  const [pending, setPending] = useState<PendingChange | null>(null);
  const [busy, setBusy] = useState(false);
  const [errorKey, setErrorKey] = useState<ProductI18nKey | null>(null);

  const teachers = users
    .filter(
      (user) =>
        user.status === 'Active' &&
        user.roles.includes(UserRole.TEACHER) &&
        !user.roles.includes(UserRole.ADMIN)
    )
    .sort((a, b) => a.name.localeCompare(b.name, locale) || a.email.localeCompare(b.email));
  const teacherLabel = (teacher: User) =>
    teachers.some((other) => other.id !== teacher.id && other.name === teacher.name)
      ? `${teacher.name} (${teacher.email})`
      : teacher.name;

  const currentTeacher = exclusiveAccess
    ? teachers.find((teacher) => teacher.id === exclusiveTeacherId)
    : undefined;
  const adminsOnly = exclusiveAccess && !currentTeacher;
  const value = currentTeacher?.id ?? (adminsOnly ? ADMINS_ONLY_VALUE : SHARED_VALUE);

  const loadPreview = async (teacher: User): Promise<void> => {
    const { reservations } = await trpc.classrooms.previewExclusiveTeacher.query({
      classroomId,
      teacherId: teacher.id,
    });
    setPending({ teacher, reservations });
  };

  const showError = (error: unknown) => {
    reportError('Failed to change classroom exclusive access:', error);
    const key = getErrorKey(error);
    setErrorKey(key);
    // The chosen person is no longer offered once the list is fresh.
    if (key === 'classroomExclusive.error.notATeacher') void fetchUsers();
  };

  const select = async (next: string) => {
    setErrorKey(null);
    if (next === SHARED_VALUE) {
      setPending({ teacher: null });
      return;
    }
    const teacher = teachers.find((candidate) => candidate.id === next);
    if (!teacher) return;
    setBusy(true);
    try {
      await loadPreview(teacher);
    } catch (error) {
      showError(error);
    } finally {
      setBusy(false);
    }
  };

  const confirm = async () => {
    if (!pending || busy) return;
    setBusy(true);
    setErrorKey(null);
    try {
      await trpc.classrooms.setExclusiveTeacher.mutate({
        classroomId,
        teacherId: pending.teacher?.id ?? null,
        confirmedReservationIds: pending.teacher
          ? pending.reservations.map((reservation) => reservation.id)
          : [],
      });
    } catch (error) {
      showError(error);
      // Show the new list so that nothing is deleted without having been seen.
      if (
        pending.teacher &&
        getErrorKey(error) === 'classroomExclusive.error.reservationsChanged'
      ) {
        await loadPreview(pending.teacher).catch(showError);
      }
      setBusy(false);
      return;
    }
    try {
      // Stay busy until the new access is on screen.
      await onChanged();
    } catch (error) {
      reportError('Failed to refresh after changing classroom access:', error);
    }
    setPending(null);
    setBusy(false);
  };

  const closeDialog = () => {
    setPending(null);
    setErrorKey(null);
  };

  const reservations = pending?.teacher ? pending.reservations : [];
  const confirmLabel = !pending?.teacher
    ? t('classroomExclusive.share.action')
    : reservations.length === 0
      ? t('classroomExclusive.assign.action')
      : reservations.length === 1
        ? t('classroomExclusive.assign.actionDeleteSingular')
        : t('classroomExclusive.assign.actionDeletePlural', { count: reservations.length });

  return (
    <section
      data-testid="classroom-exclusive-access-card"
      className="rounded-lg border border-slate-200 bg-slate-50 p-4"
    >
      <label
        htmlFor={selectId}
        className="block text-xs font-semibold uppercase tracking-wider text-slate-500"
      >
        {t('classroomExclusive.label')}
      </label>

      {hasData ? (
        <>
          <select
            id={selectId}
            aria-describedby={helpId}
            value={value}
            disabled={busy}
            onChange={(event) => void select(event.target.value)}
            className="mt-2 w-full rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm text-slate-900 shadow-sm outline-none focus:border-blue-500 disabled:bg-slate-50 disabled:text-slate-500"
          >
            <option value={SHARED_VALUE}>{t('classroomExclusive.shared')}</option>
            {adminsOnly ? (
              <option value={ADMINS_ONLY_VALUE} disabled>
                {t('classroomExclusive.adminsOnly')}
              </option>
            ) : null}
            {teachers.map((teacher) => (
              <option key={teacher.id} value={teacher.id}>
                {teacherLabel(teacher)}
              </option>
            ))}
          </select>
          <p id={helpId} className="mt-2 text-xs text-slate-500">
            {currentTeacher
              ? t('classroomExclusive.help.exclusive', { name: teacherLabel(currentTeacher) })
              : t(
                  adminsOnly
                    ? 'classroomExclusive.help.adminsOnly'
                    : 'classroomExclusive.help.shared'
                )}
          </p>
        </>
      ) : usersError ? (
        <div className="mt-2 flex flex-wrap items-center gap-3">
          <p className="text-sm text-red-600" role="alert">
            {t('classroomExclusive.usersError')}
          </p>
          <Button size="sm" variant="outline" onClick={() => void fetchUsers()}>
            {t('common.retry')}
          </Button>
        </div>
      ) : (
        <p className="mt-2 text-sm text-slate-500">{t('classroomExclusive.loading')}</p>
      )}

      {errorKey && !pending ? (
        <p className="mt-2 text-sm text-red-600" role="alert">
          {t(errorKey)}
        </p>
      ) : null}

      <ConfirmDialog
        isOpen={pending !== null}
        title={t(
          pending?.teacher ? 'classroomExclusive.assign.title' : 'classroomExclusive.share.title'
        )}
        confirmLabel={confirmLabel}
        confirmVariant={reservations.length > 0 ? 'danger' : 'primary'}
        isLoading={busy}
        errorMessage={errorKey ? t(errorKey) : undefined}
        onClose={closeDialog}
        onConfirm={confirm}
      >
        <p className="text-sm text-slate-700">
          {pending?.teacher
            ? t('classroomExclusive.assign.body', { name: teacherLabel(pending.teacher) })
            : t('classroomExclusive.share.body')}
        </p>
        {reservations.length > 0 ? (
          <>
            <p className="text-sm font-medium text-slate-900">
              {t('classroomExclusive.assign.deleted')}
            </p>
            <div
              tabIndex={0}
              className="max-h-48 space-y-2 overflow-y-auto rounded-lg border border-slate-200 p-3 text-sm"
            >
              {groupByTeacher(reservations).map(([teacherId, group]) => (
                <div key={teacherId}>
                  <p className="font-medium text-slate-800">{group[0].teacherName}</p>
                  <ul className="list-disc pl-5 text-slate-600">
                    {group.map((reservation) => (
                      <li key={reservation.id}>{formatReservation(reservation, locale)}</li>
                    ))}
                  </ul>
                </div>
              ))}
            </div>
          </>
        ) : null}
      </ConfirmDialog>
    </section>
  );
}
