import React, { useCallback, useEffect, useRef, useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { ShieldAlert } from 'lucide-react';
import type { ClassroomAppRequest, ClassroomApprovedApp } from '@openpath/shared';
import { normalizeAppIdentityKey } from '@openpath/shared/app-identity';

import { useT } from '../../i18n/product-i18n';
import { PENDING_CLASSROOM_APP_REQUESTS_QUERY_KEY } from '../../hooks/usePendingDomainRequests';
import { trpc } from '../../lib/trpc';
import { Button } from '../ui/Button';
import { Modal } from '../ui/Modal';
import { formatMachineName } from '../../lib/machine-name';

export interface ClassroomAppsClient {
  listApprovedApps(input: { classroomId: string }): Promise<ClassroomApprovedApp[]>;
  listAppRequests(input: {
    classroomId?: string;
    status?: 'pending' | 'approved' | 'rejected';
  }): Promise<ClassroomAppRequest[]>;
  approveAppRequest(input: { requestId: string }): Promise<ClassroomApprovedApp>;
  rejectAppRequest(input: { requestId: string; note?: string }): Promise<{ ok: true }>;
  removeApprovedApp(input: { approvedAppId: string }): Promise<{ ok: true }>;
}

export const defaultClassroomAppsClient: ClassroomAppsClient = {
  listApprovedApps: (input) => trpc.classrooms.listApprovedApps.query(input),
  listAppRequests: (input) => trpc.classrooms.listAppRequests.query(input),
  approveAppRequest: (input) => trpc.classrooms.approveAppRequest.mutate(input),
  rejectAppRequest: (input) => trpc.classrooms.rejectAppRequest.mutate(input),
  removeApprovedApp: (input) => trpc.classrooms.removeApprovedApp.mutate(input),
};

export interface ClassroomAppsCardProps {
  classroomId: string;
  client?: ClassroomAppsClient;
  /** Reports the number of pending requests after every load, for the tab counter. */
  onPendingCountChange?: (count: number) => void;
}

function appIdentity(productName: string, publisherOrganization: string): string {
  return `${productName} · ${publisherOrganization}`;
}

export default function ClassroomAppsCard({
  classroomId,
  client = defaultClassroomAppsClient,
  onPendingCountChange,
}: ClassroomAppsCardProps): React.ReactElement {
  const t = useT();
  const queryClient = useQueryClient();
  const tRef = useRef(t);
  tRef.current = t;
  const onPendingCountChangeRef = useRef(onPendingCountChange);
  onPendingCountChangeRef.current = onPendingCountChange;
  const [approved, setApproved] = useState<ClassroomApprovedApp[]>([]);
  const [requests, setRequests] = useState<ClassroomAppRequest[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [approveTarget, setApproveTarget] = useState<ClassroomAppRequest | null>(null);
  const [rejectTarget, setRejectTarget] = useState<ClassroomAppRequest | null>(null);
  const [removeTarget, setRemoveTarget] = useState<ClassroomApprovedApp | null>(null);
  const [rejectNote, setRejectNote] = useState('');
  const [busy, setBusy] = useState(false);
  const [actionError, setActionError] = useState<string | null>(null);
  const reloadSeqRef = useRef(0);

  const reload = useCallback(async () => {
    const seq = ++reloadSeqRef.current;
    setLoading(true);
    setError(null);
    try {
      const [approvedApps, pendingRequests] = await Promise.all([
        client.listApprovedApps({ classroomId }),
        client.listAppRequests({ classroomId, status: 'pending' }),
      ]);
      if (seq !== reloadSeqRef.current) return;
      setApproved(approvedApps);
      setRequests(pendingRequests);
      onPendingCountChangeRef.current?.(pendingRequests.length);
    } catch {
      if (seq !== reloadSeqRef.current) return;
      setError(tRef.current('classroomApps.error'));
    } finally {
      if (seq === reloadSeqRef.current) {
        setLoading(false);
      }
    }
  }, [classroomId, client]);

  // The load of the classroom shown now, or null once the card is gone, for late changes.
  const reloadRef = useRef<(() => Promise<void>) | null>(null);

  useEffect(() => {
    reloadRef.current = reload;
    void reload();
    return () => {
      reloadRef.current = null;
      reloadSeqRef.current += 1;
    };
  }, [reload]);

  useEffect(() => {
    setApproveTarget(null);
    setRejectTarget(null);
    setRemoveTarget(null);
    setRejectNote('');
    setActionError(null);
  }, [classroomId]);

  const runAction = useCallback(
    async (action: () => Promise<unknown>, options?: { invalidatePendingRequests?: boolean }) => {
      if (busy) return;
      setBusy(true);
      setActionError(null);
      try {
        await action();
        setApproveTarget(null);
        setRejectTarget(null);
        setRemoveTarget(null);
        setRejectNote('');
        if (options?.invalidatePendingRequests) {
          await queryClient.invalidateQueries({
            queryKey: PENDING_CLASSROOM_APP_REQUESTS_QUERY_KEY,
          });
        }
        await reloadRef.current?.();
      } catch {
        setActionError(tRef.current('classroomApps.actionError'));
      } finally {
        setBusy(false);
      }
    },
    [busy, queryClient]
  );

  const approve = useCallback(async () => {
    if (!approveTarget) return;
    await runAction(() => client.approveAppRequest({ requestId: approveTarget.id }), {
      invalidatePendingRequests: true,
    });
  }, [approveTarget, client, runAction]);

  const reject = useCallback(async () => {
    if (!rejectTarget) return;
    const note = rejectNote.trim();
    await runAction(
      () =>
        client.rejectAppRequest(
          note.length > 0 ? { requestId: rejectTarget.id, note } : { requestId: rejectTarget.id }
        ),
      { invalidatePendingRequests: true }
    );
  }, [client, rejectNote, rejectTarget, runAction]);

  const remove = useCallback(async () => {
    if (!removeTarget) return;
    await runAction(() => client.removeApprovedApp({ approvedAppId: removeTarget.id }));
  }, [client, removeTarget, runAction]);

  return (
    <section data-testid="classroom-apps-card" className="space-y-4">
      <div className="rounded-lg border border-slate-200 bg-white p-4 shadow-sm">
        <h3 className="text-base font-semibold text-slate-900">
          {t('classroomApps.pending.title')}
        </h3>
        {loading ? (
          <p className="mt-3 text-sm text-slate-500">{t('classroomApps.loading')}</p>
        ) : error ? (
          <p className="mt-3 text-sm text-red-600">{error}</p>
        ) : requests.length === 0 ? (
          <p className="mt-3 text-sm text-slate-500">{t('classroomApps.pending.empty')}</p>
        ) : (
          <ul className="mt-3 space-y-3">
            {requests.map((request) => (
              <li
                key={request.id}
                className="rounded-md border border-slate-200 p-3"
                data-testid="pending-app-request"
              >
                <div className="flex flex-wrap items-start justify-between gap-3">
                  <div className="min-w-0 break-words">
                    <p
                      data-testid="app-request-identity"
                      className="text-base font-semibold text-slate-900"
                    >
                      {appIdentity(request.productName, request.publisherOrganization)}
                    </p>
                    <p data-testid="app-request-secondary" className="mt-1 text-xs text-slate-500">
                      {request.displayName} · {request.sampleBinary}
                    </p>
                    {request.reason ? (
                      <p className="mt-1 text-xs text-slate-600">{request.reason}</p>
                    ) : null}
                    {request.requestCount > 1 || request.machineHostnames.length > 0 ? (
                      <p className="mt-1 text-xs text-slate-500">
                        {t('classroomApps.requests.machines', {
                          count: request.requestCount,
                          machines: request.machineHostnames
                            .slice(0, 3)
                            .map(formatMachineName)
                            .join(', '),
                        })}
                      </p>
                    ) : null}
                    {request.interpreterWarning ? (
                      <p className="mt-1 inline-flex items-center gap-1 text-xs text-amber-700">
                        <ShieldAlert size={14} />
                        {t('classroomApps.warning.badge')}
                      </p>
                    ) : null}
                  </div>
                  <div className="flex gap-2">
                    <Button
                      size="sm"
                      onClick={() => {
                        setActionError(null);
                        setApproveTarget(request);
                      }}
                    >
                      {t('classroomApps.action.approve')}
                    </Button>
                    <Button
                      size="sm"
                      variant="outline"
                      onClick={() => {
                        setActionError(null);
                        setRejectNote('');
                        setRejectTarget(request);
                      }}
                    >
                      {t('classroomApps.action.reject')}
                    </Button>
                  </div>
                </div>
              </li>
            ))}
          </ul>
        )}
      </div>

      <div className="rounded-lg border border-slate-200 bg-white p-4 shadow-sm">
        <h3 className="text-base font-semibold text-slate-900">{t('classroomApps.title')}</h3>
        {loading ? (
          <p className="mt-3 text-sm text-slate-500">{t('classroomApps.loading')}</p>
        ) : error ? (
          <p className="mt-3 text-sm text-red-600">{error}</p>
        ) : approved.length === 0 ? (
          <p className="mt-3 text-sm text-slate-500">{t('classroomApps.allowed.empty')}</p>
        ) : (
          <ul className="mt-3 space-y-3">
            {approved.map((app) => (
              <li
                key={app.id}
                className="rounded-md border border-slate-200 p-3"
                data-testid="allowed-app-row"
              >
                <div className="flex flex-wrap items-start justify-between gap-3">
                  <div className="min-w-0 break-words">
                    <p className="text-base font-semibold text-slate-900">
                      {appIdentity(app.productName, app.publisherOrganization)}
                    </p>
                    <p className="mt-1 text-xs text-slate-500">
                      {t('classroomApps.allowed.approvedBy', {
                        user: app.approvedBy,
                        date: new Date(app.approvedAt).toLocaleString(),
                      })}
                    </p>
                    {app.interpreterWarning ? (
                      <p className="mt-1 inline-flex items-center gap-1 text-xs text-amber-700">
                        <ShieldAlert size={14} />
                        {t('classroomApps.warning.badge')}
                      </p>
                    ) : null}
                  </div>
                  <Button
                    size="sm"
                    variant="outline"
                    onClick={() => {
                      setActionError(null);
                      setRemoveTarget(app);
                    }}
                  >
                    {t('classroomApps.action.remove')}
                  </Button>
                </div>
              </li>
            ))}
          </ul>
        )}
      </div>

      {actionError && !approveTarget && !rejectTarget && !removeTarget ? (
        <p className="text-sm text-red-600" role="alert">
          {actionError}
        </p>
      ) : null}

      <Modal
        isOpen={approveTarget !== null}
        onClose={() => {
          if (!busy) setApproveTarget(null);
        }}
        title={t('classroomApps.approve.title')}
      >
        {approveTarget ? (
          <div className="space-y-4">
            <p className="text-sm text-slate-700">
              {t('classroomApps.approve.body', {
                identity: appIdentity(
                  approveTarget.productName,
                  approveTarget.publisherOrganization
                ),
              })}
            </p>
            {approveTarget.interpreterWarning ? (
              <div
                className="rounded-md border border-amber-200 bg-amber-50 p-3 text-sm text-amber-800"
                role="alert"
              >
                <p>{t('classroomApps.warning.interpreter')}</p>
                {normalizeAppIdentityKey(approveTarget.productName) === 'WINDOWSTERMINAL' ? (
                  <p className="mt-2">{t('classroomApps.warning.terminal')}</p>
                ) : null}
              </div>
            ) : null}
            {actionError ? <p className="text-sm text-red-600">{actionError}</p> : null}
            <div className="flex justify-end gap-2">
              <Button variant="outline" onClick={() => setApproveTarget(null)} disabled={busy}>
                {t('common.cancel')}
              </Button>
              <Button onClick={() => void approve()} isLoading={busy}>
                {t('classroomApps.action.approve')}
              </Button>
            </div>
          </div>
        ) : null}
      </Modal>

      <Modal
        isOpen={rejectTarget !== null}
        onClose={() => {
          if (!busy) setRejectTarget(null);
        }}
        title={t('classroomApps.reject.title')}
      >
        {rejectTarget ? (
          <div className="space-y-4">
            <p className="text-sm text-slate-700">
              {t('classroomApps.reject.body', {
                identity: appIdentity(rejectTarget.productName, rejectTarget.publisherOrganization),
              })}
            </p>
            <div>
              <label
                htmlFor="classroom-app-reject-note"
                className="mb-1 block text-sm font-medium text-slate-700"
              >
                {t('classroomApps.reject.noteLabel')}
              </label>
              <textarea
                id="classroom-app-reject-note"
                value={rejectNote}
                onChange={(event) => setRejectNote(event.target.value)}
                maxLength={500}
                rows={3}
                placeholder={t('classroomApps.reject.notePlaceholder')}
                className="w-full rounded-md border border-slate-300 px-3 py-2 text-sm"
              />
            </div>
            {actionError ? <p className="text-sm text-red-600">{actionError}</p> : null}
            <div className="flex justify-end gap-2">
              <Button variant="outline" onClick={() => setRejectTarget(null)} disabled={busy}>
                {t('common.cancel')}
              </Button>
              <Button variant="danger" onClick={() => void reject()} isLoading={busy}>
                {t('classroomApps.reject.confirm')}
              </Button>
            </div>
          </div>
        ) : null}
      </Modal>

      <Modal
        isOpen={removeTarget !== null}
        onClose={() => {
          if (!busy) setRemoveTarget(null);
        }}
        title={t('classroomApps.remove.title')}
      >
        {removeTarget ? (
          <div className="space-y-4">
            <p className="text-sm text-slate-700">
              {t('classroomApps.remove.body', {
                identity: appIdentity(removeTarget.productName, removeTarget.publisherOrganization),
              })}
            </p>
            {actionError ? <p className="text-sm text-red-600">{actionError}</p> : null}
            <div className="flex justify-end gap-2">
              <Button variant="outline" onClick={() => setRemoveTarget(null)} disabled={busy}>
                {t('common.cancel')}
              </Button>
              <Button variant="danger" onClick={() => void remove()} isLoading={busy}>
                {t('classroomApps.remove.confirm')}
              </Button>
            </div>
          </div>
        ) : null}
      </Modal>
    </section>
  );
}
