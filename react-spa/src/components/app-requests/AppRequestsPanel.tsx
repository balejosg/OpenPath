import React, { useCallback, useEffect, useRef, useState } from 'react';
import { ShieldAlert } from 'lucide-react';
import { normalizeAppIdentityKey, type ClassroomAppRequest } from '@openpath/shared';

import { useT } from '../../i18n/product-i18n';
import {
  defaultClassroomAppsClient,
  type ClassroomAppsClient,
} from '../classrooms/ClassroomAppsCard';
import { Button } from '../ui/Button';
import { Modal } from '../ui/Modal';

export interface AppRequestsPanelProps {
  client?: ClassroomAppsClient;
}

export default function AppRequestsPanel({
  client = defaultClassroomAppsClient,
}: AppRequestsPanelProps): React.ReactElement {
  const t = useT();
  const tRef = useRef(t);
  tRef.current = t;
  const [requests, setRequests] = useState<ClassroomAppRequest[]>([]);
  const [classroomNames, setClassroomNames] = useState<Map<string, string>>(new Map());
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [approveTarget, setApproveTarget] = useState<ClassroomAppRequest | null>(null);
  const [rejectTarget, setRejectTarget] = useState<ClassroomAppRequest | null>(null);
  const [rejectNote, setRejectNote] = useState('');
  const [busy, setBusy] = useState(false);
  const [actionError, setActionError] = useState<string | null>(null);
  const reloadSeqRef = useRef(0);

  const reload = useCallback(async () => {
    const seq = ++reloadSeqRef.current;
    setLoading(true);
    setError(null);
    try {
      const [pending, classrooms] = await Promise.all([
        client.listAppRequests({ status: 'pending' }),
        client.listClassrooms ? client.listClassrooms().catch(() => []) : Promise.resolve([]),
      ]);
      if (seq !== reloadSeqRef.current) return;
      const names = new Map<string, string>();
      for (const classroom of classrooms) {
        const label =
          classroom.displayName && classroom.displayName.length > 0
            ? classroom.displayName
            : classroom.name;
        names.set(classroom.id, label);
      }
      setClassroomNames(names);
      setRequests(pending);
    } catch {
      if (seq !== reloadSeqRef.current) return;
      setError(tRef.current('classroomApps.error'));
    } finally {
      if (seq === reloadSeqRef.current) {
        setLoading(false);
      }
    }
  }, [client]);

  useEffect(() => {
    void reload();
  }, [reload]);

  const runAction = useCallback(
    async (action: () => Promise<unknown>) => {
      if (busy) return;
      setBusy(true);
      setActionError(null);
      try {
        await action();
        setApproveTarget(null);
        setRejectTarget(null);
        setRejectNote('');
        await reload();
      } catch {
        setActionError(tRef.current('classroomApps.actionError'));
      } finally {
        setBusy(false);
      }
    },
    [busy, reload]
  );

  const approve = useCallback(async () => {
    if (!approveTarget) return;
    await runAction(() => client.approveAppRequest({ requestId: approveTarget.id }));
  }, [approveTarget, client, runAction]);

  const reject = useCallback(async () => {
    if (!rejectTarget) return;
    const note = rejectNote.trim();
    await runAction(() =>
      client.rejectAppRequest(
        note.length > 0 ? { requestId: rejectTarget.id, note } : { requestId: rejectTarget.id }
      )
    );
  }, [client, rejectNote, rejectTarget, runAction]);

  return (
    <section
      data-testid="app-requests-panel"
      className="rounded-lg border border-slate-200 bg-white p-4 shadow-sm"
    >
      <h2 className="text-base font-semibold text-slate-900">
        {t('classroomApps.requests.title')}
      </h2>
      {loading ? (
        <p className="mt-3 text-sm text-slate-500">{t('classroomApps.loading')}</p>
      ) : error ? (
        <p className="mt-3 text-sm text-red-600">{error}</p>
      ) : requests.length === 0 ? (
        <p className="mt-3 text-sm text-slate-500">{t('classroomApps.requests.empty')}</p>
      ) : (
        <ul className="mt-3 space-y-3">
          {requests.map((request) => (
            <li
              key={request.id}
              className="rounded-md border border-slate-200 p-3"
              data-testid="global-app-request"
            >
              <div className="flex flex-wrap items-start justify-between gap-3">
                <div>
                  <p
                    data-testid="app-request-identity"
                    className="text-base font-semibold text-slate-900"
                  >
                    {request.productName} · {request.publisherOrganization}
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
                        machines: request.machineHostnames.slice(0, 3).join(', '),
                      })}
                    </p>
                  ) : null}
                  <p className="mt-1 text-xs text-slate-500">
                    {t('classroomApps.requests.classroom', {
                      classroomId: classroomNames.get(request.classroomId) ?? request.classroomId,
                    })}
                  </p>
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
                identity: `${approveTarget.productName} · ${approveTarget.publisherOrganization}`,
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
                identity: `${rejectTarget.productName} · ${rejectTarget.publisherOrganization}`,
              })}
            </p>
            <div>
              <label
                htmlFor="global-app-reject-note"
                className="mb-1 block text-sm font-medium text-slate-700"
              >
                {t('classroomApps.reject.noteLabel')}
              </label>
              <textarea
                id="global-app-reject-note"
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
    </section>
  );
}
