import { describe, expect, it } from 'vitest';
import {
  ApprovalDuration,
  DEFAULT_APPROVAL_DURATION as SHARED_DEFAULT_APPROVAL_DURATION,
} from '@openpath/shared/schemas';

import { APPROVAL_DURATIONS, DEFAULT_APPROVAL_DURATION } from '../approval-duration';

describe('approval-duration local mirror', () => {
  it('stays in sync with the @openpath/shared duration enum and default', () => {
    expect(APPROVAL_DURATIONS).toEqual(ApprovalDuration.options);
    expect(DEFAULT_APPROVAL_DURATION).toBe(SHARED_DEFAULT_APPROVAL_DURATION);
  });
});
