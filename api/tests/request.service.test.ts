import { describe, it } from 'node:test';
import assert from 'node:assert/strict';

import * as requestServiceModule from '../src/services/request.service.js';
import requestServiceDefault, { RequestService } from '../src/services/request.service.js';
import * as requestCommand from '../src/services/request-command.service.js';
import * as requestQuery from '../src/services/request-query.service.js';
import * as requestHistory from '../src/services/request-history.service.js';
import {
  canApproveResolvedTarget,
  parseOptionalStoredRequest,
  parseStoredRequest,
  toErrorMessage,
} from '../src/services/request-command-shared.js';
import type { JWTPayload } from '../src/lib/auth.js';

function makeUser(overrides: Partial<JWTPayload> = {}): JWTPayload {
  return {
    sub: 'user-1',
    email: 'teacher@example.com',
    name: 'Teacher',
    roles: [{ role: 'teacher', groupIds: ['group-1'] }],
    type: 'access',
    iat: 1,
    exp: 9999999999,
    ...overrides,
  };
}

void describe('request.service facade', () => {
  void it('re-exports the exact 17 named exports, RequestService, and default export', () => {
    const expectedMap: Record<string, unknown> = {
      createRequest: requestCommand.createRequest,
      getRequestStatus: requestQuery.getRequestStatus,
      approveRequest: requestCommand.approveRequest,
      rejectRequest: requestCommand.rejectRequest,
      listRequests: requestQuery.listRequests,
      getRequest: requestQuery.getRequest,
      deleteRequest: requestCommand.deleteRequest,
      getStats: requestQuery.getStats,
      listGroupsForUser: requestQuery.listGroupsForUser,
      listBlockedDomains: requestQuery.listBlockedDomains,
      checkDomainBlocked: requestQuery.checkDomainBlocked,
      getApprovalGroupsForUser: requestQuery.getApprovalGroupsForUser,
      allowRequest: requestHistory.allowRequest,
      setRequestDuration: requestHistory.setRequestDuration,
      revokeRequest: requestHistory.revokeRequest,
      restoreRequest: requestHistory.restoreRequest,
      clearRequestHistory: requestHistory.clearRequestHistory,
    };

    const expectedKeys = Object.keys(expectedMap).sort();
    assert.equal(expectedKeys.length, 17);
    assert.equal(requestServiceDefault, RequestService);
    assert.deepEqual(Object.keys(RequestService).sort(), expectedKeys);

    const namedKeys = Object.keys(requestServiceModule)
      .filter((key) => key !== 'default' && key !== 'RequestService')
      .sort();
    assert.deepEqual(namedKeys, expectedKeys);

    for (const [key, expectedFn] of Object.entries(expectedMap)) {
      assert.equal(
        (RequestService as Record<string, unknown>)[key],
        expectedFn,
        `RequestService.${key} mismatch`
      );
      assert.equal(
        (requestServiceModule as Record<string, unknown>)[key],
        expectedFn,
        `named.${key} mismatch`
      );
    }
  });
});

void describe('request-command-shared pure helpers', () => {
  void it('formats Error instances and primitive values via toErrorMessage', () => {
    assert.equal(toErrorMessage(new Error('boom')), 'boom');
    assert.equal(toErrorMessage('plain-error'), 'plain-error');
    assert.equal(toErrorMessage(42), '42');
  });

  void it('evaluates canApproveResolvedTarget for admin, teacher matches, and denials', () => {
    const target = { id: 'grp-id-1', name: 'math-101' };

    const admin = makeUser({ roles: [{ role: 'admin', groupIds: [] }] });
    assert.equal(canApproveResolvedTarget(admin, 'other-slug', target), true);

    const teacherByRaw = makeUser({ roles: [{ role: 'teacher', groupIds: ['raw-slug'] }] });
    assert.equal(canApproveResolvedTarget(teacherByRaw, 'raw-slug', target), true);

    const teacherById = makeUser({ roles: [{ role: 'teacher', groupIds: ['grp-id-1'] }] });
    assert.equal(canApproveResolvedTarget(teacherById, 'raw-slug', target), true);

    const teacherByName = makeUser({ roles: [{ role: 'teacher', groupIds: ['math-101'] }] });
    assert.equal(canApproveResolvedTarget(teacherByName, 'raw-slug', target), true);

    const unauthorizedTeacher = makeUser({ roles: [{ role: 'teacher', groupIds: ['other'] }] });
    assert.equal(canApproveResolvedTarget(unauthorizedTeacher, 'raw-slug', target), false);
  });

  void it('parses valid stored requests and rejects invalid payloads', () => {
    const valid = {
      id: 'req-1',
      domain: 'example.com',
      groupId: 'grp-1',
      reason: 'Needed for class',
      requesterEmail: 'student@example.com',
      source: 'extension',
      status: 'pending',
      createdAt: '2026-01-01T00:00:00.000Z',
      updatedAt: '2026-01-01T00:00:00.000Z',
      resolutionNote: '',
      resolvedAt: null,
      resolvedBy: null,
      clientVersion: '1.0.0',
      errorType: null,
      machineHostname: 'pc-01',
      originHost: 'example.com',
      originPage: 'https://example.com',
    };

    assert.deepEqual(parseStoredRequest(valid), valid);
    assert.equal(parseOptionalStoredRequest(null), null);
    assert.deepEqual(parseOptionalStoredRequest(valid), valid);

    assert.throws(() => parseStoredRequest(null), /Invalid request payload/);
    assert.throws(
      () => parseStoredRequest({ ...valid, status: 'invalid-status' }),
      /Invalid request payload/
    );
  });
});
