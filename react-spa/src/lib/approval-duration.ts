import type { ApprovalDuration } from '@openpath/shared/schemas';

/**
 * Local mirror of ApprovalDuration and DEFAULT_APPROVAL_DURATION from
 * @openpath/shared/schemas. NEVER import those runtime values in SPA source:
 * the schemas module drags zod and every shared schema into the bundle.
 * __tests__/approval-duration.test.ts asserts this stays in sync.
 */
export const APPROVAL_DURATIONS: readonly ApprovalDuration[] = [
  'permanent',
  'class',
  '1h',
  '2h',
  'end_of_day',
];

export const DEFAULT_APPROVAL_DURATION: ApprovalDuration = 'permanent';
