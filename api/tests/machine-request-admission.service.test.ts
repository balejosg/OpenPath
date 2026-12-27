import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import type { AuthenticatedMachine } from '../src/lib/server-request-auth.js';
import type { MachineRequestAdmissionDeps } from '../src/services/machine-request-admission.service.js';

process.env.NODE_ENV = 'test';
process.env.JWT_SECRET = 'test-jwt-secret';

type AccessResult =
  | { ok: true; machine: AuthenticatedMachine; requestedHostname: string }
  | {
      ok: false;
      error: 'invalid-token' | 'hostname-mismatch';
      requestedHostname: string;
      machine?: AuthenticatedMachine;
    };

const testMachine: AuthenticatedMachine = {
  agentRing: 'stable',
  classroomId: 'classroom-1',
  configPosture: null,
  createdAt: null,
  downloadTokenHash: 'hash',
  decommissionAttempt: null,
  decommissionCommandId: null,
  decommissionFailedAt: null,
  decommissionLastError: null,
  decommissionRequestedAt: null,
  decommissionRequestedBy: null,
  decommissionStartedAt: null,
  downloadTokenLastRotatedAt: null,
  firefoxRegistration: null,
  hostname: 'lab-host-01',
  id: 'machine-1',
  lastSeen: null,
  reportedHostname: null,
  updatedAt: null,
  version: 'test',
};

function createDeps(overrides: Partial<MachineRequestAdmissionDeps> = {}): {
  createdRequests: Record<string, unknown>[];
  deps: Partial<MachineRequestAdmissionDeps>;
} {
  const createdRequests: Record<string, unknown>[] = [];
  const deps: Partial<MachineRequestAdmissionDeps> = {
    createRequest: (input) => {
      createdRequests.push(input as unknown as Record<string, unknown>);
      return Promise.resolve({ ok: true, data: { id: 'request-1', status: 'pending' } });
    },
    logger: { warn: (): void => undefined },
    resolveMachinePolicyContext: () =>
      Promise.resolve({
        classroomId: 'classroom-1',
        classroomName: 'Classroom 1',
        groupId: 'group-1',
        mode: 'grouped',
        reason: 'manual',
      }),
    resolveMachineRequestTokenHostnameAccess: (): Promise<AccessResult> =>
      Promise.resolve({
        ok: true,
        machine: testMachine,
        requestedHostname: 'lab-host-01',
      }) as ReturnType<MachineRequestAdmissionDeps['resolveMachineRequestTokenHostnameAccess']>,
    ...overrides,
  };

  return { deps, createdRequests };
}

await describe('machine request admission service — submit path', async () => {
  const { createSubmittedMachineRequest } =
    await import('../src/services/machine-request-admission.service.js');

  await test('unrestricted classroom rejects manual submissions', async () => {
    const { deps } = createDeps({
      resolveMachinePolicyContext: () =>
        Promise.resolve({
          classroomId: 'classroom-1',
          classroomName: 'Classroom 1',
          groupId: null,
          mode: 'unrestricted',
          reason: 'manual',
        }),
    });

    const result = await createSubmittedMachineRequest(
      { domainRaw: 'example.com', hostnameRaw: 'lab-host-01', token: 'token' },
      deps
    );

    assert.deepEqual(result, {
      ok: false,
      error: {
        code: 'BAD_REQUEST',
        message: 'Machine classroom is unrestricted and does not require access requests',
        reason: 'classroom_unrestricted',
      },
    });
  });

  await test('resolves policy for the authenticated machine and files into its group', async () => {
    const seenMachines: { id: string; classroomId: string | null }[] = [];
    const { deps, createdRequests } = createDeps({
      resolveMachinePolicyContext: (machine) => {
        seenMachines.push({ id: machine.id, classroomId: machine.classroomId });
        return Promise.resolve({
          classroomId: 'classroom-1',
          classroomName: 'Classroom 1',
          groupId: 'exemption-group',
          mode: 'grouped',
          reason: 'exemption',
        });
      },
    });

    const result = await createSubmittedMachineRequest(
      { domainRaw: 'example.com', hostnameRaw: 'lab-host-01', token: 'token' },
      deps
    );

    assert.ok(result.ok);
    assert.deepEqual(seenMachines, [{ id: 'machine-1', classroomId: 'classroom-1' }]);
    assert.equal(result.data.groupId, 'exemption-group');
    assert.equal(createdRequests[0]?.groupId, 'exemption-group');
  });

  await test('accepts localhost submissions', async () => {
    const { deps, createdRequests } = createDeps();

    const result = await createSubmittedMachineRequest(
      { domainRaw: 'http://localhost/', hostnameRaw: 'lab-host-01', token: 'token' },
      deps
    );

    assert.ok(result.ok);
    assert.equal(result.data.domain, 'localhost');
    assert.equal(createdRequests.length, 1);
    assert.equal(createdRequests[0]?.domain, 'localhost');
  });

  await test('accepts local-file submissions as the canonical file:// rule', async () => {
    const { deps, createdRequests } = createDeps();

    const result = await createSubmittedMachineRequest(
      { domainRaw: 'file://', hostnameRaw: 'lab-host-01', token: 'token' },
      deps
    );

    assert.ok(result.ok);
    assert.equal(result.data.domain, 'file://');
    assert.equal(createdRequests.length, 1);
    assert.equal(createdRequests[0]?.domain, 'file://');
  });

  await test('rejects local-file submissions that carry a path', async () => {
    const { deps, createdRequests } = createDeps();

    const result = await createSubmittedMachineRequest(
      {
        domainRaw: 'file:///C:/Users/alumno/juego.html',
        hostnameRaw: 'lab-host-01',
        token: 'token',
      },
      deps
    );

    assert.equal(result.ok, false);
    assert.equal(createdRequests.length, 0);
  });

  await test('manual submissions return the exact request host', async () => {
    const { deps, createdRequests } = createDeps();

    const result = await createSubmittedMachineRequest(
      { domainRaw: 'Video.CDN.Example.COM', hostnameRaw: 'lab-host-01', token: 'token' },
      deps
    );

    assert.ok(result.ok);
    assert.equal(result.data.domain, 'video.cdn.example.com');
    assert.equal(createdRequests.length, 1);
    const createdRequest = createdRequests[0];
    assert.ok(createdRequest);
    assert.equal(createdRequest.domain, 'video.cdn.example.com');
    assert.equal(createdRequest.source, 'firefox-extension');
  });
});
