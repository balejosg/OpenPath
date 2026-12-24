import { describe, test } from 'node:test';
import assert from 'node:assert/strict';

import { TEST_RUN_ID, bearerAuth, uniqueDomain } from './test-utils.js';
import { computeMachineProofToken } from '../src/lib/machine-proof.js';
import {
  MACHINE_AUTH_SCOPE_SHARED_SECRET,
  createClassroom,
  createGroup,
  extractMachineToken,
  getAdminToken,
  getApiUrl,
  getEnrollmentTicket,
  registerMachine,
  registerMachineAuthScopeLifecycle,
  trpcMutate,
} from './machine-auth-scope-test-harness.js';

registerMachineAuthScopeLifecycle();

const APP_REQUEST = {
  publisherName: 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
  productName: 'VISUAL STUDIO CODE',
  displayName: 'Visual Studio Code',
  sampleBinary: 'Code.exe',
  reason: 'class work',
  clientVersion: '1.0.0',
};

async function registerRequestTokenMachine(
  name: string,
  existingClassroomId?: string
): Promise<{
  classroomId: string;
  machine: { machineHostname: string; machineToken: string };
  requestToken: string;
}> {
  const classroomId =
    existingClassroomId ??
    (await createClassroom(
      `${name}-room-${TEST_RUN_ID}`,
      await createGroup(`${name}-group-${TEST_RUN_ID}`)
    ));
  const enrollmentToken = await getEnrollmentTicket(classroomId, getAdminToken());
  const response = await fetch(`${getApiUrl()}/api/machines/register`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...bearerAuth(enrollmentToken) },
    body: JSON.stringify({ hostname: name, classroomId }),
  });
  assert.equal(response.status, 200);
  const data = (await response.json()) as {
    machineHostname: string;
    requestToken?: unknown;
    whitelistUrl: string;
  };
  assert.equal(typeof data.requestToken, 'string');

  return {
    classroomId,
    machine: {
      machineHostname: data.machineHostname,
      machineToken: extractMachineToken(data.whitelistUrl),
    },
    requestToken: data.requestToken as string,
  };
}

async function submitUnblockRequest(hostname: string, value: string): Promise<Response> {
  return fetch(`${getApiUrl()}/api/requests/submit`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({
      domain: uniqueDomain('request-token'),
      reason: 'needed for class',
      hostname,
      token: value,
      origin_host: 'machine.local',
    }),
  });
}

void describe('Machine authentication scope - operational endpoints', { timeout: 45_000 }, () => {
  void test('machine operational endpoints reject global shared-secret-only access and accept machine tokens', async () => {
    const groupId = await createGroup(`machine-group-${TEST_RUN_ID}`);
    const classroomId = await createClassroom(`machine-room-${TEST_RUN_ID}`, groupId);
    const enrollmentToken = await getEnrollmentTicket(classroomId, getAdminToken());
    const machine = await registerMachine({
      classroomId,
      hostname: 'machine-scope-host',
      enrollmentToken,
    });

    const legacyProof = computeMachineProofToken(
      machine.machineHostname,
      MACHINE_AUTH_SCOPE_SHARED_SECRET
    );

    const sharedSecretHealth = await trpcMutate(
      'healthReports.submit',
      {
        hostname: machine.machineHostname,
        status: 'HEALTHY',
      },
      bearerAuth(MACHINE_AUTH_SCOPE_SHARED_SECRET)
    );
    assert.equal(sharedSecretHealth.status, 401);

    const legacyRequest = await fetch(`${getApiUrl()}/api/requests/submit`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        domain: uniqueDomain('legacy-proof'),
        reason: 'legacy proof should be rejected',
        hostname: machine.machineHostname,
        token: legacyProof,
      }),
    });
    assert.equal(legacyRequest.status, 403);

    const machineHealth = await trpcMutate(
      'healthReports.submit',
      {
        hostname: machine.machineHostname,
        status: 'HEALTHY',
        dnsmasqRunning: true,
        dnsResolving: true,
      },
      bearerAuth(machine.machineToken)
    );
    assert.equal(machineHealth.status, 200);

    const requestResponse = await fetch(`${getApiUrl()}/api/requests/submit`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        domain: uniqueDomain('machine-token'),
        reason: 'machine token should work',
        hostname: machine.machineHostname,
        token: machine.machineToken,
        origin_host: 'machine.local',
      }),
    });
    assert.equal(requestResponse.status, 200);

    // The machine token is readable on the endpoint: it must not be replaceable.
    const rotationAttempt = await fetch(
      `${getApiUrl()}/api/machines/${machine.machineHostname}/rotate-download-token`,
      {
        method: 'POST',
        headers: bearerAuth(machine.machineToken),
      }
    );
    assert.equal(rotationAttempt.status, 404);

    const sameTokenHealth = await trpcMutate(
      'healthReports.submit',
      {
        hostname: machine.machineHostname,
        status: 'HEALTHY',
      },
      bearerAuth(machine.machineToken)
    );
    assert.equal(sameTokenHealth.status, 200);
  });

  void test('the request token files unblock and app requests for its own machine only', async () => {
    const { machine, requestToken } = await registerRequestTokenMachine('request-token-allowed');

    assert.notEqual(requestToken, machine.machineToken);

    const unblock = await submitUnblockRequest(machine.machineHostname, requestToken);
    assert.equal(unblock.status, 200);

    const otherHost = await submitUnblockRequest('another-host', requestToken);
    assert.equal(otherHost.status, 403);

    const appRequest = await fetch(`${getApiUrl()}/api/machines/app-requests`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', ...bearerAuth(requestToken) },
      body: JSON.stringify(APP_REQUEST),
    });
    assert.equal(appRequest.status, 200);
    const { requestId } = (await appRequest.json()) as { requestId: string };

    const appStatus = await fetch(`${getApiUrl()}/api/machines/app-requests/${requestId}`, {
      headers: bearerAuth(requestToken),
    });
    assert.equal(appStatus.status, 200);
  });

  void test('the request token is refused wherever the machine token acts as the machine', async () => {
    const { machine, requestToken } = await registerRequestTokenMachine('request-token-refused');

    const health = await trpcMutate(
      'healthReports.submit',
      { hostname: machine.machineHostname, status: 'HEALTHY' },
      bearerAuth(requestToken)
    );
    assert.equal(health.status, 401);

    const agentRoutes: { path: string; method?: string }[] = [
      { path: '/api/machines/events' },
      { path: `/api/machines/events?token=${encodeURIComponent(requestToken)}` },
      { path: '/api/machines/client-config' },
      { path: '/api/machines/decommission/ack', method: 'POST' },
      { path: '/api/agent/windows/manifest' },
      { path: '/api/agent/windows/bundle.zip' },
      { path: '/api/agent/windows/files/OpenPath.ps1' },
      { path: '/api/agent/linux/manifest' },
      { path: '/api/agent/linux/packages/1.0.0' },
    ];
    for (const route of agentRoutes) {
      const usesQueryToken = route.path.includes('?token=');
      const response = await fetch(`${getApiUrl()}${route.path}`, {
        method: route.method ?? 'GET',
        headers: usesQueryToken ? {} : bearerAuth(requestToken),
      });
      assert.equal(response.status, 403, route.path.split('?')[0]);
      await response.body?.cancel();
    }

    const whitelistFor = async (value: string): Promise<string> => {
      const response = await fetch(`${getApiUrl()}/w/${encodeURIComponent(value)}/whitelist.txt`);
      return response.text();
    };
    const ownList = await whitelistFor(machine.machineToken);
    const unknownTokenList = await whitelistFor('unknown-token');
    assert.notEqual(ownList, unknownTokenList);
    assert.equal(await whitelistFor(requestToken), unknownTokenList);
  });

  void test('registering the machine again retires the previous request token', async () => {
    const first = await registerRequestTokenMachine('request-token-renewed');
    const second = await registerRequestTokenMachine('request-token-renewed', first.classroomId);
    assert.equal(second.machine.machineHostname, first.machine.machineHostname);

    const stale = await submitUnblockRequest(first.machine.machineHostname, first.requestToken);
    assert.equal(stale.status, 403);
    const staleApps = await fetch(`${getApiUrl()}/api/machines/app-requests/appreq-1`, {
      headers: bearerAuth(first.requestToken),
    });
    assert.equal(staleApps.status, 403);

    const current = await submitUnblockRequest(second.machine.machineHostname, second.requestToken);
    assert.equal(current.status, 200);
  });
});
