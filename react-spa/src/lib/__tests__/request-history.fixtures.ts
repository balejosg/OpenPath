import type { DomainRequest } from '@openpath/api';
import type { RequestAccess } from '@openpath/shared/schemas';

export const randomHost = () => `h${Math.random().toString(36).slice(2, 10)}.example`;

export const access = (
  state: RequestAccess['state'],
  rules: string[] = [],
  extra: Partial<RequestAccess> = {}
): RequestAccess => ({ state, rules, expiresAt: null, untilClassEnds: false, ...extra });

let nextId = 0;

export function request(overrides: Partial<DomainRequest> = {}): DomainRequest {
  nextId += 1;
  return {
    id: `req-${nextId.toString()}`,
    domain: randomHost(),
    reason: 'Need for class',
    requesterEmail: 'teacher@example.com',
    groupId: 'group-1',
    source: 'manual',
    status: 'approved',
    createdAt: '2026-03-01T09:00:00.000Z',
    updatedAt: '2026-03-01T10:00:00.000Z',
    resolvedAt: '2026-03-01T10:00:00.000Z',
    resolvedBy: 'Ana',
    ...overrides,
  };
}

export const groups = [
  { id: 'g1', path: 'group-1', name: 'Grupo 1', ownerUserId: 'admin-1' },
  { id: 'g2', path: 'group-2', name: 'Grupo 2', ownerUserId: 'teacher-2' },
];
