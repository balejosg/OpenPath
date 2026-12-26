import { describe, it } from 'node:test';
import assert from 'node:assert';
import {
  ApprovalScope,
  ClearRequestHistoryDTO,
  MAX_CLEAR_HISTORY_IDS,
  RequestAccess,
  MAX_BULK_DELETE_RULES,
  RequestAccessUndo,
  RestoreRulesDTO,
  RevokeAccessMode,
  DomainRequest,
  DomainSchema,
  RequestBlockCause,
} from '../src/schemas/index.js';

describe('DomainSchema', () => {
  it('accepts valid domains', () => {
    const valid = [
      'google.com',
      'sub.domain.co.uk',
      '*.example.com',
      'a-b.test.org',
      'test.io',
      'www.example.com',
      'api.v2.example.org',
    ];
    valid.forEach((domain) => {
      assert.doesNotThrow(() => DomainSchema.parse(domain), `Should accept: ${domain}`);
    });
  });

  it('rejects invalid domains', () => {
    const invalid = ['', 'a', 'ab', 'abc', '-invalid.com', 'double..dots.com', '.startdot.com'];
    invalid.forEach((domain) => {
      assert.throws(() => DomainSchema.parse(domain), `Should reject: ${domain}`);
    });
  });

  it('accepts wildcard domains', () => {
    assert.doesNotThrow(() => DomainSchema.parse('*.example.com'));
    assert.doesNotThrow(() => DomainSchema.parse('*.sub.domain.org'));
  });

  it('enforces max length (253 chars)', () => {
    const longDomain = `${'a'.repeat(250)}.com`;
    assert.throws(() => DomainSchema.parse(longDomain));
  });

  it('enforces label max length (63 chars)', () => {
    const longLabel = `${'a'.repeat(64)}.com`;
    assert.throws(() => DomainSchema.parse(longLabel));
  });

  it('accepts labels up to 63 chars', () => {
    const maxLabel = `${'a'.repeat(63)}.com`;
    assert.doesNotThrow(() => DomainSchema.parse(maxLabel));
  });

  it('accepts localhost and rejects other single-label names', () => {
    assert.doesNotThrow(() => DomainSchema.parse('localhost'));
    for (const domain of ['intranet', 'router', 'printer']) {
      assert.throws(() => DomainSchema.parse(domain), `Should reject: ${domain}`);
    }
  });

  it('rejects localhost subdomains and wildcard localhost', () => {
    for (const domain of ['app.localhost', '*.localhost', '*.x.localhost']) {
      assert.throws(() => DomainSchema.parse(domain), `Should reject: ${domain}`);
    }
  });

  it('accepts the file:// rule and rejects file:// paths in access requests', () => {
    assert.doesNotThrow(() => DomainSchema.parse('file://'));
    for (const domain of ['file:', 'file:///C:/aula/', 'file://servidor/x']) {
      assert.throws(() => DomainSchema.parse(domain), `Should reject: ${domain}`);
    }
  });
});

const domainRequestBase = {
  id: 'req-1',
  domain: 'gemini.google.com',
  reason: 'Needed for class',
  requesterEmail: 'student@example.com',
  groupId: 'group-1',
  status: 'pending',
  createdAt: '2026-11-26T10:00:00.000Z',
  updatedAt: '2026-11-26T10:00:00.000Z',
  resolvedAt: null,
  resolvedBy: null,
} as const;

describe('DomainRequest blockCause', () => {
  it('accepts a request without blockCause', () => {
    assert.doesNotThrow(() => DomainRequest.parse(domainRequestBase));
  });

  it('accepts a blocked_by_rule cause with matchedRule', () => {
    const parsed = DomainRequest.parse({
      ...domainRequestBase,
      blockCause: { kind: 'blocked_by_rule', matchedRule: '*.google.com' },
    });
    assert.deepStrictEqual(parsed.blockCause, {
      kind: 'blocked_by_rule',
      matchedRule: '*.google.com',
    });
  });

  it('accepts already_allowed, disabled_in_whitelist, and not_allowed causes', () => {
    assert.doesNotThrow(() =>
      DomainRequest.parse({
        ...domainRequestBase,
        blockCause: { kind: 'already_allowed', matchedRule: 'google.com' },
      })
    );
    assert.doesNotThrow(() =>
      DomainRequest.parse({
        ...domainRequestBase,
        blockCause: { kind: 'disabled_in_whitelist', matchedRule: 'google.com' },
      })
    );
    assert.doesNotThrow(() =>
      DomainRequest.parse({
        ...domainRequestBase,
        blockCause: { kind: 'not_allowed' },
      })
    );
  });

  it('rejects blocked_by_rule without matchedRule', () => {
    assert.throws(() =>
      DomainRequest.parse({
        ...domainRequestBase,
        blockCause: { kind: 'blocked_by_rule' },
      })
    );
  });
});

describe('ApprovalScope', () => {
  it('accepts host and family only', () => {
    assert.strictEqual(ApprovalScope.parse('host'), 'host');
    assert.strictEqual(ApprovalScope.parse('family'), 'family');
    assert.throws(() => ApprovalScope.parse('root'));
  });
});

describe('RequestBlockCause', () => {
  it('rejects unknown kinds', () => {
    assert.throws(() => RequestBlockCause.parse({ kind: 'other' }));
  });
});

describe('Reviewed request access', () => {
  const access = { state: 'allowed', rules: ['a.example.com'], expiresAt: null };
  const removedRule = {
    value: 'a.example.com',
    comment: null,
    expiresAt: '2026-12-26T10:00:00.000Z',
    boundClassroomId: null,
    boundGroupSource: null,
    restoreDisabled: false,
  };

  it('requires every access field', () => {
    assert.doesNotThrow(() => RequestAccess.parse({ ...access, untilClassEnds: false }));
    assert.throws(() => RequestAccess.parse(access));
    assert.throws(() => RequestAccess.parse({ ...access, state: 'open', untilClassEnds: false }));
  });

  it('accepts the two revoke modes only', () => {
    assert.strictEqual(RevokeAccessMode.parse('remove_rules'), 'remove_rules');
    assert.strictEqual(RevokeAccessMode.parse('block_host'), 'block_host');
    assert.throws(() => RevokeAccessMode.parse('delete'));
  });

  it('validates undo data', () => {
    assert.doesNotThrow(() =>
      RequestAccessUndo.parse({
        removedRules: [removedRule],
        blockedHost: null,
        blockWasDisabled: false,
      })
    );
    assert.throws(() =>
      RequestAccessUndo.parse({
        removedRules: [{ ...removedRule, expiresAt: 'tomorrow' }],
        blockedHost: null,
        blockWasDisabled: false,
      })
    );
    assert.throws(() =>
      RequestAccessUndo.parse({
        removedRules: Array.from({ length: 51 }, () => removedRule),
        blockedHost: null,
        blockWasDisabled: false,
      })
    );
  });

  it('limits how many deleted rules one call restores', () => {
    const rule = {
      groupId: 'group-1',
      type: 'blocked_path',
      value: 'example.com/games',
      enabled: false,
      comment: null,
      expiresAt: null,
      boundClassroomId: null,
      boundGroupSource: null,
      restoreDisabled: false,
    };
    const rules = Array.from({ length: MAX_BULK_DELETE_RULES }, () => rule);
    assert.doesNotThrow(() => RestoreRulesDTO.parse({ rules }));
    assert.throws(() => RestoreRulesDTO.parse({ rules: [...rules, rule] }));
    assert.throws(() => RestoreRulesDTO.parse({ rules: [] }));
    assert.throws(() => RestoreRulesDTO.parse({ rules: [{ ...rule, type: 'other' }] }));
  });

  it('limits how many requests one call clears', () => {
    const ids = Array.from({ length: MAX_CLEAR_HISTORY_IDS }, (_, index) => `req_${index}`);
    assert.doesNotThrow(() => ClearRequestHistoryDTO.parse({ ids }));
    assert.throws(() => ClearRequestHistoryDTO.parse({ ids: [...ids, 'req_more'] }));
    assert.throws(() => ClearRequestHistoryDTO.parse({ ids: [] }));
  });
});
