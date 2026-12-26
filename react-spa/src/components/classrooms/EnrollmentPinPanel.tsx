import React, { useCallback, useEffect, useRef, useState } from 'react';
import { Check, Clock, Copy, KeyRound, RefreshCw, ShieldX } from 'lucide-react';

import { useT } from '../../i18n/product-i18n';
import { trpc } from '../../lib/trpc';

export interface ClassroomEnrollmentPinState {
  active: boolean;
  pin: string | null;
  expiresAt: string | null;
  useCount: number;
}

export interface EnrollmentPinClient {
  getActivePin(classroomId: string): Promise<ClassroomEnrollmentPinState>;
  generatePin(classroomId: string): Promise<ClassroomEnrollmentPinState>;
  revokePin(classroomId: string): Promise<ClassroomEnrollmentPinState>;
}

export interface EnrollmentPinPanelProps {
  classroomId: string;
  variant?: 'bar' | 'modal';
  client?: EnrollmentPinClient;
}

const defaultClient: EnrollmentPinClient = {
  async getActivePin(classroomId) {
    return trpc.enrollmentPin.getActivePin.query({ classroomId });
  },
  async generatePin(classroomId) {
    return trpc.enrollmentPin.generatePin.mutate({ classroomId });
  },
  async revokePin(classroomId) {
    return trpc.enrollmentPin.revokePin.mutate({ classroomId });
  },
};

// The classroom view mounts the machines-card bar and the enrollment modal as
// two panels for the same classroom. Generating a PIN revokes the previous one,
// so a change made in one panel must reach every other panel of that classroom:
// a panel that kept the revoked PIN would hand out a code the installer rejects.
type PinStateListener = (state: ClassroomEnrollmentPinState) => void;
const pinStateListeners = new Map<string, Set<PinStateListener>>();

function subscribePinState(classroomId: string, listener: PinStateListener): () => void {
  const listeners = pinStateListeners.get(classroomId) ?? new Set<PinStateListener>();
  listeners.add(listener);
  pinStateListeners.set(classroomId, listeners);
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) pinStateListeners.delete(classroomId);
  };
}

function publishPinState(classroomId: string, state: ClassroomEnrollmentPinState): void {
  for (const listener of pinStateListeners.get(classroomId) ?? []) listener(state);
}

function formatRemaining(milliseconds: number): string {
  const totalSeconds = Math.max(0, Math.floor(milliseconds / 1000));
  const hours = Math.floor(totalSeconds / 3600);
  const minutes = String(Math.floor((totalSeconds % 3600) / 60)).padStart(2, '0');
  const seconds = String(totalSeconds % 60).padStart(2, '0');
  return hours > 0 ? `${String(hours)}:${minutes}:${seconds}` : `${minutes}:${seconds}`;
}

export default function EnrollmentPinPanel({
  classroomId,
  variant = 'bar',
  client = defaultClient,
}: EnrollmentPinPanelProps): React.ReactElement | null {
  const t = useT();
  const tRef = useRef(t);
  tRef.current = t;
  const [state, setState] = useState<ClassroomEnrollmentPinState | null>(null);
  const [loading, setLoading] = useState(true);
  const [busy, setBusy] = useState<'generate' | 'revoke' | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [copied, setCopied] = useState(false);
  const [confirming, setConfirming] = useState<'generate' | 'revoke' | null>(null);
  const [nowMs, setNowMs] = useState(() => Date.now());

  useEffect(() => {
    let cancelled = false;
    setState(null);
    setError(null);
    setLoading(true);
    setCopied(false);
    setConfirming(null);

    void client
      .getActivePin(classroomId)
      .then((nextState) => {
        if (cancelled) return;
        setState(nextState);
      })
      .catch(() => {
        if (cancelled) return;
        setState(null);
        setError(tRef.current('enroll.pin.error'));
      })
      .finally(() => {
        if (cancelled) return;
        setLoading(false);
      });

    return () => {
      cancelled = true;
    };
  }, [classroomId, client]);

  useEffect(
    () =>
      subscribePinState(classroomId, (nextState) => {
        setState(nextState);
        setLoading(false);
        setCopied(false);
        setConfirming(null);
      }),
    [classroomId]
  );

  useEffect(() => {
    const ticker = window.setInterval(() => setNowMs(Date.now()), 1000);
    return () => window.clearInterval(ticker);
  }, []);

  const runAction = useCallback(
    async (action: 'generate' | 'revoke') => {
      if (busy) return;
      setConfirming(null);
      setBusy(action);
      setError(null);
      try {
        const nextState =
          action === 'generate'
            ? await client.generatePin(classroomId)
            : await client.revokePin(classroomId);
        publishPinState(classroomId, nextState);
        setNowMs(Date.now());
      } catch {
        setError(tRef.current('enroll.pin.error'));
      } finally {
        setBusy(null);
      }
    },
    [busy, classroomId, client]
  );

  const handleCopy = useCallback(() => {
    if (!state?.pin) return;
    try {
      void navigator.clipboard.writeText(state.pin).then(() => {
        setCopied(true);
        window.setTimeout(() => setCopied(false), 1500);
      });
    } catch {
      // Clipboard access is best-effort; the PIN remains visible for manual entry.
    }
  }, [state?.pin]);

  const expiresAtMs = state?.expiresAt ? Date.parse(state.expiresAt) : Number.NaN;
  const hasExpiry = Number.isFinite(expiresAtMs);
  const isExpired = hasExpiry && expiresAtMs <= nowMs;
  const isActive = Boolean(state?.active && state.pin && !isExpired);
  const remaining = hasExpiry ? formatRemaining(expiresAtMs - nowMs) : '';
  const expiresAtLabel = hasExpiry ? new Date(expiresAtMs).toLocaleTimeString() : '';

  const barClassName = isActive
    ? 'mb-4 rounded-lg border border-amber-200 bg-amber-50/70 px-4 py-3'
    : 'mb-4 rounded-lg border border-slate-200 bg-slate-50 px-4 py-2';

  const content = (
    <div
      data-testid={variant === 'bar' ? 'classroom-enrollment-pin-bar' : 'enrollment-pin-panel'}
      className={
        variant === 'bar'
          ? barClassName
          : 'rounded-lg border border-slate-200 bg-slate-50 px-4 py-3'
      }
    >
      <div className="flex flex-wrap items-center justify-between gap-3">
        <div className="flex items-center gap-2 text-sm font-semibold text-slate-900">
          <KeyRound size={16} className="text-amber-600" />
          <span>{t('enroll.pin.title')}</span>
        </div>

        {loading ? (
          <span className="text-xs text-slate-500">{t('enroll.pin.loading')}</span>
        ) : isActive && state?.pin ? (
          <div className="flex flex-wrap items-center gap-2">
            <span
              data-testid="enrollment-pin-code"
              className="rounded-md border border-amber-300 bg-white px-3 py-1 font-mono text-base font-bold tracking-widest text-slate-900"
            >
              {state.pin}
            </span>
            <button
              type="button"
              onClick={handleCopy}
              className="inline-flex items-center gap-1 rounded-md border border-slate-300 bg-white px-2.5 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50 touch:min-h-11"
            >
              {copied ? <Check size={14} className="text-green-600" /> : <Copy size={14} />}
              {copied ? t('enroll.pin.copied') : t('enroll.pin.copy')}
            </button>
            <span className="inline-flex items-center gap-1 text-xs text-slate-600">
              <Clock size={14} />
              {t('enroll.pin.expiresIn', {
                remaining,
                time: expiresAtLabel,
              })}
            </span>
            <span className="text-xs text-slate-600">
              {t('enroll.pin.useCount', { count: state.useCount })}
            </span>
            {confirming ? (
              <>
                <span className="text-xs font-medium text-red-700">
                  {confirming === 'generate'
                    ? t('enroll.pin.confirmRegenerate')
                    : t('enroll.pin.confirmRevoke')}
                </span>
                <button
                  type="button"
                  onClick={() => void runAction(confirming)}
                  disabled={busy !== null}
                  className="rounded-md bg-red-600 px-2.5 py-1.5 text-xs font-medium text-white hover:bg-red-700 disabled:opacity-50 touch:min-h-11"
                >
                  {confirming === 'generate'
                    ? t('enroll.pin.confirmRegenerateAction')
                    : t('enroll.pin.confirmRevokeAction')}
                </button>
                <button
                  type="button"
                  onClick={() => setConfirming(null)}
                  className="rounded-md border border-slate-300 bg-white px-2.5 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50 touch:min-h-11"
                >
                  {t('common.cancel')}
                </button>
              </>
            ) : (
              <>
                <button
                  type="button"
                  onClick={() => setConfirming('generate')}
                  disabled={busy !== null}
                  className="inline-flex items-center gap-1 rounded-md border border-slate-300 bg-white px-2.5 py-1.5 text-xs font-medium text-slate-700 hover:bg-slate-50 disabled:opacity-50 touch:min-h-11"
                >
                  <RefreshCw size={14} />
                  {t('enroll.pin.regenerate')}
                </button>
                <button
                  type="button"
                  onClick={() => setConfirming('revoke')}
                  disabled={busy !== null}
                  className="inline-flex items-center gap-1 rounded-md border border-red-300 bg-white px-2.5 py-1.5 text-xs font-medium text-red-700 hover:bg-red-50 disabled:opacity-50 touch:min-h-11"
                >
                  <ShieldX size={14} />
                  {t('enroll.pin.revoke')}
                </button>
              </>
            )}
          </div>
        ) : (
          <div className="flex flex-wrap items-center gap-2">
            <span className="text-xs text-slate-600">{t('enroll.pin.notActive')}</span>
            <button
              type="button"
              onClick={() => void runAction('generate')}
              disabled={busy !== null}
              className="inline-flex items-center gap-1 rounded-md bg-blue-600 px-3 py-1.5 text-xs font-medium text-white hover:bg-blue-700 disabled:opacity-50 touch:min-h-11"
            >
              <KeyRound size={14} />
              {busy === 'generate' ? t('enroll.pin.generating') : t('enroll.pin.generate')}
            </button>
          </div>
        )}
      </div>

      {variant === 'modal' ? (
        <p className="mt-2 text-xs text-slate-600">{t('enroll.pin.instructions')}</p>
      ) : null}
      {error ? (
        <p role="alert" className="mt-2 text-xs text-red-600">
          {error}
        </p>
      ) : null}
    </div>
  );

  return content;
}
