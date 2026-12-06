import type { ApprovalScope } from '@openpath/shared/schemas';

/**
 * Local mirror of DEFAULT_APPROVAL_SCOPE from @openpath/shared
 * (shared/src/schemas/index.ts). NEVER import that runtime value from
 * '@openpath/shared/schemas' in SPA source: the schemas module drags zod and
 * every shared schema into the bundle (known ~17 to ~46 MB e2e memory
 * regression). __tests__/approval-scope.test.ts asserts this value stays
 * identical to the shared source of truth.
 */
export const DEFAULT_APPROVAL_SCOPE: ApprovalScope = 'family';
