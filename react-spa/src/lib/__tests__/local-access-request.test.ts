import { describe, expect, it } from 'vitest';
import {
  getInitialApprovalDuration,
  getLocalApprovalWarning,
  getRequestDisplayName,
} from '../local-access-request';

const t = (key: string) => key;

describe('local access requests', () => {
  it('names the local rules and keeps ordinary domains', () => {
    expect(getRequestDisplayName('file://', t)).toBe('domainRequests.local.files');
    expect(getRequestDisplayName('localhost', t)).toBe('domainRequests.local.servers');
    expect(getRequestDisplayName('example.com', t)).toBe('example.com');
  });

  it('warns only about the local rules', () => {
    expect(getLocalApprovalWarning('file://', t)).toBe('domainRequests.local.filesWarning');
    expect(getLocalApprovalWarning('localhost', t)).toBe('domainRequests.local.serversWarning');
    expect(getLocalApprovalWarning('example.com', t)).toBeNull();
  });

  it('always starts an approval with a temporary duration', () => {
    expect(getInitialApprovalDuration({ classDurationAvailable: true })).toBe('class');
    expect(getInitialApprovalDuration({ classDurationAvailable: false })).toBe('1h');
    expect(getInitialApprovalDuration({})).toBe('1h');
  });
});
