import { describe, expect, it } from 'vitest';
import {
  ApprovalScope,
  DEFAULT_APPROVAL_SCOPE as SHARED_DEFAULT_APPROVAL_SCOPE,
} from '@openpath/shared/schemas';

import { DEFAULT_APPROVAL_SCOPE } from '../approval-scope';

describe('approval-scope local mirror', () => {
  it('stays in sync with the @openpath/shared default approval scope', () => {
    expect(DEFAULT_APPROVAL_SCOPE).toBe(SHARED_DEFAULT_APPROVAL_SCOPE);
    expect(ApprovalScope.options).toContain(DEFAULT_APPROVAL_SCOPE);
  });
});
