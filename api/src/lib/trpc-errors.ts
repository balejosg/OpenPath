import { withReason } from '@openpath/shared/request-log';
import { TRPCError } from '@trpc/server';

import type { Reason } from './reasons.js';

type TrpcErrorCode = ConstructorParameters<typeof TRPCError>[0]['code'];

/** A refusal that says why on the request line. */
export function refusal(code: TrpcErrorCode, message: string, reason: Reason): TRPCError {
  return withReason(new TRPCError({ code, message }), reason);
}

/** The tRPC error of a service error result. */
export function toServiceTrpcError(error: {
  code: TrpcErrorCode;
  message: string;
  reason?: Reason | undefined;
}): TRPCError {
  return error.reason === undefined
    ? new TRPCError({ code: error.code, message: error.message })
    : refusal(error.code, error.message, error.reason);
}
