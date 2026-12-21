import assert from 'node:assert/strict';
import { test } from 'node:test';

import {
  isLocalContentBlockedError,
  isLoopbackBlockedError,
  resolveUnblockRequestDomain,
} from '../src/lib/local-access-request.js';

void test('local block reasons match exactly or with a host suffix', () => {
  assert.equal(isLocalContentBlockedError(' LOCAL_CONTENT_NOT_ALLOWED '), true);
  assert.equal(isLocalContentBlockedError('LOCAL_CONTENT_NOT_ALLOWED_OTHER'), false);
  assert.equal(isLoopbackBlockedError('LOOPBACK_NOT_ALLOWED:127.0.0.1'), true);
  assert.equal(isLoopbackBlockedError('NS_ERROR_UNKNOWN_HOST'), false);
});

void test('unblock requests name the governing rule, or the domain itself', () => {
  assert.equal(resolveUnblockRequestDomain('juego.html', ['LOCAL_CONTENT_NOT_ALLOWED']), 'file://');
  assert.equal(resolveUnblockRequestDomain('127.0.0.1', []), 'localhost');
  assert.equal(
    resolveUnblockRequestDomain('nas.local', ['LOOPBACK_NOT_ALLOWED:nas.local']),
    'localhost'
  );
  assert.equal(
    resolveUnblockRequestDomain('example.com', ['NS_ERROR_UNKNOWN_HOST']),
    'example.com'
  );
});
