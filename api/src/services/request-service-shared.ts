import type { Reason } from '../lib/reasons.js';

export interface RequestServiceError {
  code: 'CONFLICT' | 'NOT_FOUND' | 'FORBIDDEN' | 'BAD_REQUEST';
  message: string;
  reason?: Reason;
}

export type RequestResult<T> = { ok: true; data: T } | { ok: false; error: RequestServiceError };
