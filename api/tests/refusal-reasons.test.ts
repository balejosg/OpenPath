/**
 * One behaviour test per reason code: the request line says why the answer was what it was.
 */
import { after, before, describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { once } from 'node:events';
import type { AddressInfo } from 'node:net';

import { eq } from 'drizzle-orm';

import { requestLines, type LogLine } from './helpers/log-capture.js';

process.env.NODE_ENV = 'test';
process.env.JWT_SECRET = 'refusal-reasons-test-secret';
process.env.MACHINE_UNKNOWN_TOKEN_MODE = 'reject';

const { createApp } = await import('../src/app.js');
const { loadConfig, setConfigForTests } = await import('../src/config.js');
const auth = await import('../src/lib/auth.js');
const { hashMachineToken } = await import('../src/lib/machine-download-token.js');
const { generateEnrollmentToken } = await import('../src/lib/enrollment-token.js');
const setupStorage = await import('../src/lib/setup-storage.js');
const { stopDbEventBridge, stopScheduleBoundaryTicker } = await import('../src/lib/rule-events.js');
const { resetDb } = await import('./runtime/db.js');
const schema = await import('../src/db/index.js');
const { db, closeConnection } = schema;

const HOUR = 60 * 60 * 1000;
const GROUP = 'rr-group';

const config = loadConfig({ ...process.env, ENABLE_SWAGGER: 'false' });
setConfigForTests(config);

let base = '';
let server: import('node:http').Server;

type Who = 'admin' | 'owner' | 'other' | 'stranger' | null;

const USERS = {
  admin: { role: 'admin', stored: 'openpath-admin', groupIds: [] as string[] },
  // Has the exclusive classroom, and no group.
  owner: { role: 'teacher', stored: 'teacher', groupIds: [] as string[] },
  other: { role: 'teacher', stored: 'teacher', groupIds: [GROUP] },
  stranger: { role: 'teacher', stored: 'teacher', groupIds: [] as string[] },
} as const;

function headers(who: Who, extra: Record<string, string> = {}): Record<string, string> {
  if (who === null) return { 'content-type': 'application/json', ...extra };
  const { accessToken } = auth.generateTokens(
    {
      id: `rr-${who}`,
      email: `rr-${who}@school.example`,
      name: who,
      passwordHash: 'placeholder',
      googleId: undefined,
      createdAt: new Date().toISOString(),
      updatedAt: new Date().toISOString(),
      isActive: true,
    },
    [{ role: USERS[who].role, groupIds: [...USERS[who].groupIds] }]
  );
  return { 'content-type': 'application/json', authorization: `Bearer ${accessToken}`, ...extra };
}

const bearer = (token: string): Record<string, string> => ({ authorization: `Bearer ${token}` });

interface Answer {
  status: number;
  body: string;
  line: LogLine;
}

async function send(path: string, init: RequestInit = {}): Promise<Answer> {
  let status = 0;
  let body = '';
  const lines = await requestLines(async () => {
    const response = await fetch(`${base}${path}`, init);
    status = response.status;
    body = await response.text();
  });
  assert.equal(lines.length, 1, path);
  const [line] = lines;
  assert.ok(line);
  return { status, body, line };
}

async function mutate(procedure: string, input: unknown, who: Who = 'admin'): Promise<Answer> {
  return send(`/trpc/${procedure}`, {
    method: 'POST',
    headers: headers(who),
    body: JSON.stringify(input),
  });
}

async function query(procedure: string, input: unknown, who: Who = 'admin'): Promise<Answer> {
  return send(`/trpc/${procedure}?input=${encodeURIComponent(JSON.stringify(input))}`, {
    headers: headers(who),
  });
}

function createdId(answer: Answer): string {
  assert.equal(answer.status, 200, answer.body);
  return (JSON.parse(answer.body) as { result: { data: { id: string } } }).result.data.id;
}

function refused(answer: Answer, status: number, reason: string): void {
  assert.deepEqual(
    [answer.status, answer.line['openpath.result.reason']],
    [status, reason],
    answer.body
  );
}

let sequence = 0;
const unique = (prefix: string): string => `${prefix}-${String((sequence += 1))}`;

async function addClassroom(
  values: Partial<typeof schema.classrooms.$inferInsert> = {}
): Promise<string> {
  const id = unique('rr-room');
  await db.insert(schema.classrooms).values({ id, name: id, displayName: id, ...values });
  return id;
}

async function addMachine(
  classroomId: string | null
): Promise<{ id: string; hostname: string; token: string }> {
  const id = unique('rr-pc');
  const token = `token-${id}`;
  await db.insert(schema.machines).values({
    id,
    hostname: id,
    classroomId,
    downloadTokenHash: hashMachineToken(token),
  });
  return { id, hostname: id, token };
}

/** A one-off class that is running now, so that the schedule controls the classroom. */
async function addRunningClass(classroomId: string, teacherId = 'rr-other'): Promise<string> {
  const [row] = await db
    .insert(schema.schedules)
    .values({
      classroomId,
      teacherId,
      groupId: GROUP,
      dayOfWeek: null,
      startTime: null,
      endTime: null,
      startAt: new Date(Date.now() - HOUR),
      endAt: new Date(Date.now() + HOUR),
      recurrence: 'one_off',
    })
    .returning({ id: schema.schedules.id });
  assert.ok(row);
  return row.id;
}

async function addRequest(
  values: Partial<typeof schema.requests.$inferInsert> = {}
): Promise<{ id: string; domain: string }> {
  const id = unique('rr-req');
  const domain = values.domain ?? `${id}.example`;
  await db.insert(schema.requests).values({ id, domain, groupId: GROUP, ...values });
  return { id, domain };
}

async function addRule(type: 'whitelist' | 'blocked_subdomain', value: string): Promise<void> {
  await db
    .insert(schema.whitelistRules)
    .values({ id: unique('rr-rule'), groupId: GROUP, type, value });
}

const create = (domain: string, groupId = GROUP): Promise<Answer> =>
  mutate('requests.create', { domain, groupId, requesterEmail: 'pupil@school.example' }, null);

before(async () => {
  await resetDb();
  await db.insert(schema.users).values(
    Object.keys(USERS).map((who) => ({
      id: `rr-${who}`,
      email: `rr-${who}@school.example`,
      name: who,
      passwordHash: 'placeholder',
    }))
  );
  await db.insert(schema.roles).values(
    Object.entries(USERS).map(([who, user]) => ({
      id: `r-${who}`,
      userId: `rr-${who}`,
      role: user.stored,
      groupIds: [...user.groupIds],
    }))
  );
  await db.insert(schema.whitelistGroups).values({ id: GROUP, name: GROUP, displayName: GROUP });
  await db.insert(schema.roleGroups).values({ roleId: 'r-other', groupId: GROUP });

  const { app } = await createApp(config);
  server = app.listen(0, '127.0.0.1');
  await once(server, 'listening');
  base = `http://127.0.0.1:${String((server.address() as AddressInfo).port)}`;
});

after(async () => {
  server.closeAllConnections();
  server.close();
  await stopDbEventBridge();
  await stopScheduleBoundaryTicker();
  await closeConnection();
});

void describe('reasons for access requests', () => {
  void test('request_not_found', async () => {
    refused(await mutate('requests.approve', { id: 'nope' }), 404, 'request_not_found');
    refused(await mutate('requests.reject', { id: 'nope' }), 404, 'request_not_found');
    refused(await query('requests.getStatus', { id: 'nope' }, null), 404, 'request_not_found');
    refused(await send('/api/requests/status/nope'), 404, 'request_not_found');
  });

  void test('request_not_pending', async () => {
    const { id } = await addRequest({ status: 'rejected' });
    refused(await mutate('requests.approve', { id }), 400, 'request_not_pending');
    refused(await mutate('requests.reject', { id }), 400, 'request_not_pending');
  });

  void test('request_still_pending', async () => {
    const { id } = await addRequest();
    refused(await mutate('requests.allow', { id }), 400, 'request_still_pending');
  });

  void test('request_already_pending, and no reason once a request is created', async () => {
    const first = await create('twice.example');
    assert.equal(first.status, 200, first.body);
    assert.equal(first.line['openpath.result.reason'], undefined);
    refused(await create('twice.example'), 409, 'request_already_pending');
  });

  void test('group_permission_denied', async () => {
    const { id } = await addRequest();
    refused(await mutate('requests.reject', { id }, 'stranger'), 403, 'group_permission_denied');
    refused(await mutate('requests.approve', { id }, 'stranger'), 403, 'group_permission_denied');
    refused(await query('requests.get', { id }, 'stranger'), 403, 'group_permission_denied');
    refused(
      await mutate('requests.check', { domain: 'x.example', groupId: GROUP }, 'stranger'),
      403,
      'group_permission_denied'
    );
    const reviewed = await addRequest({ status: 'approved' });
    refused(
      await mutate('requests.clearHistory', { ids: [reviewed.id] }, 'stranger'),
      403,
      'group_permission_denied'
    );
  });

  void test('group_not_found', async () => {
    refused(await create('nowhere.example', 'no-such-group'), 400, 'group_not_found');
    const { id } = await addRequest();
    refused(
      await mutate('requests.approve', { id, groupId: 'no-such-group' }),
      400,
      'group_not_found'
    );
  });

  void test('temporary_with_unblock', async () => {
    const { id } = await addRequest();
    refused(
      await mutate('requests.approve', { id, unblock: true, duration: '1h' }),
      400,
      'temporary_with_unblock'
    );
  });

  void test('class_duration_unavailable', async () => {
    const { id } = await addRequest();
    refused(
      await mutate('requests.approve', { id, duration: 'class' }),
      400,
      'class_duration_unavailable'
    );
  });

  void test('blocked_by_rule', async () => {
    await addRule('blocked_subdomain', 'blocked.example');
    const { id } = await addRequest({ domain: 'blocked.example' });
    refused(await mutate('requests.approve', { id }), 400, 'blocked_by_rule');
  });

  void test('access_no_longer_allowed', async () => {
    const { id } = await addRequest({ status: 'approved' });
    refused(
      await mutate('requests.setDuration', { id, duration: '1h' }),
      409,
      'access_no_longer_allowed'
    );
  });

  void test('local_access_only_removable', async () => {
    await addRule('whitelist', 'localhost');
    const { id } = await addRequest({ domain: 'localhost', status: 'approved' });
    refused(
      await mutate('requests.revoke', { id, mode: 'block_host' }),
      400,
      'local_access_only_removable'
    );
  });

  void test('undo_data_mismatch', async () => {
    const { id } = await addRequest({ status: 'rejected' });
    const undo = { removedRules: [], blockedHost: 'another.example', blockWasDisabled: false };
    refused(await mutate('requests.restore', { id, undo }), 400, 'undo_data_mismatch');
  });

  void test('classroom_not_found when an undo names a classroom that is gone', async () => {
    const { id, domain } = await addRequest({ status: 'rejected' });
    const removed = {
      value: domain,
      comment: null,
      expiresAt: new Date(Date.now() + HOUR).toISOString(),
      boundClassroomId: 'no-such-classroom',
      boundGroupSource: 'manual',
      restoreDisabled: false,
    };
    const undo = { removedRules: [removed], blockedHost: null, blockWasDisabled: false };
    refused(await mutate('requests.restore', { id, undo }), 400, 'classroom_not_found');
  });

  void test('a batch with two refusals lists each reason once, in order', async () => {
    const { id } = await addRequest();
    const answer = await send('/trpc/requests.approve,requests.allow,requests.approve?batch=1', {
      method: 'POST',
      headers: headers('admin'),
      body: JSON.stringify({ 0: { id: 'nope' }, 1: { id }, 2: { id: 'nope' } }),
    });
    assert.equal(answer.line['openpath.result.reason'], 'request_not_found,request_still_pending');
  });
});

void describe('reasons for classrooms', () => {
  void test('classroom_not_found', async () => {
    refused(await query('classrooms.get', { id: 'nope' }), 404, 'classroom_not_found');
  });

  void test('classroom_access_denied', async () => {
    const id = await addClassroom({ defaultGroupId: GROUP });
    refused(await query('classrooms.get', { id }, 'stranger'), 403, 'classroom_access_denied');
  });

  void test('classroom_exclusive', async () => {
    const id = await addClassroom({
      defaultGroupId: GROUP,
      exclusiveAccess: true,
      exclusiveTeacherId: 'rr-owner',
    });
    // The other teacher has the group, and still does not get in.
    refused(await query('classrooms.get', { id }, 'other'), 403, 'classroom_exclusive');

    const machine = await addMachine(id);
    const request = await addRequest({ machineHostname: machine.hostname });
    refused(
      await mutate('requests.approve', { id: request.id }, 'other'),
      403,
      'classroom_exclusive'
    );
  });

  void test('not_a_teacher', async () => {
    const classroomId = await addClassroom();
    refused(
      await mutate('classrooms.setExclusiveTeacher', {
        classroomId,
        teacherId: 'nobody',
        confirmedReservationIds: [],
      }),
      400,
      'not_a_teacher'
    );
  });

  void test('unconfirmed_reservations', async () => {
    const classroomId = await addClassroom();
    await addRunningClass(classroomId, 'rr-other');
    refused(
      await mutate('classrooms.setExclusiveTeacher', {
        classroomId,
        teacherId: 'rr-owner',
        confirmedReservationIds: [],
      }),
      409,
      'unconfirmed_reservations'
    );
  });

  void test('exemption_requires_schedule', async () => {
    const classroomId = await addClassroom({ defaultGroupId: GROUP });
    const { id: machineId } = await addMachine(classroomId);
    refused(
      await mutate('classrooms.createExemption', {
        classroomId,
        machineId,
        scheduleId: '00000000-0000-4000-8000-000000000000',
      }),
      400,
      'exemption_requires_schedule'
    );
  });

  void test('schedule_not_active', async () => {
    const classroomId = await addClassroom();
    await addRunningClass(classroomId);
    const { id: machineId } = await addMachine(classroomId);
    refused(
      await mutate('classrooms.createExemption', {
        classroomId,
        machineId,
        scheduleId: '00000000-0000-0000-0000-000000000000',
      }),
      400,
      'schedule_not_active'
    );
  });

  void test('machine_not_found and machine_not_in_classroom', async () => {
    const classroomId = await addClassroom();
    const scheduleId = await addRunningClass(classroomId);
    refused(
      await mutate('classrooms.createExemption', { classroomId, machineId: 'nope', scheduleId }),
      404,
      'machine_not_found'
    );
    const { id: machineId } = await addMachine(await addClassroom());
    refused(
      await mutate('classrooms.createExemption', { classroomId, machineId, scheduleId }),
      400,
      'machine_not_in_classroom'
    );
  });

  void test('exemption_not_found', async () => {
    refused(await mutate('classrooms.deleteExemption', { id: 'nope' }), 404, 'exemption_not_found');
  });

  void test('exemption_admin_owned', async () => {
    const classroomId = await addClassroom({ defaultGroupId: GROUP });
    const { id: machineId } = await addMachine(classroomId);
    const id = createdId(
      await mutate('classrooms.createOperationalExemption', {
        classroomId,
        machineId,
        durationMinutes: 30,
        reason: 'exam',
      })
    );
    refused(
      await mutate('classrooms.deleteExemption', { id }, 'other'),
      403,
      'exemption_admin_owned'
    );
  });

  void test('role_not_allowed', async () => {
    refused(await query('users.list', {}, 'other'), 403, 'role_not_allowed');
    // Not being signed in is told by the result code alone.
    const anonymous = await mutate('requests.approve', { id: 'x' }, null);
    assert.deepEqual(
      [anonymous.status, anonymous.line['openpath.result.reason']],
      [401, undefined]
    );
  });
});

void describe('reasons for machine endpoints', () => {
  const submit = (body: unknown): Promise<Answer> =>
    send('/api/requests/submit', {
      method: 'POST',
      headers: headers(null),
      body: JSON.stringify(body),
    });

  void test('missing_machine_token and invalid_machine_token', async () => {
    for (const path of ['/api/machines/client-config', '/api/machines/events']) {
      refused(await send(path), 401, 'missing_machine_token');
      refused(await send(path, { headers: bearer('nope') }), 403, 'invalid_machine_token');
    }
    refused(
      await submit({ domain: 'a.example', hostname: 'x', token: 'nope' }),
      403,
      'invalid_machine_token'
    );
  });

  void test('hostname_mismatch', async () => {
    const machine = await addMachine(await addClassroom({ defaultGroupId: GROUP }));
    const answer = await submit({
      domain: 'a.example',
      hostname: 'another-pc',
      token: machine.token,
    });
    refused(answer, 403, 'hostname_mismatch');
    // Nothing the caller sent becomes an id.
    assert.equal(answer.line['openpath.machine.id'], undefined);
  });

  void test('missing_request_fields and invalid_domain', async () => {
    refused(await submit({}), 400, 'missing_request_fields');
    const machine = await addMachine(await addClassroom({ defaultGroupId: GROUP }));
    refused(
      await submit({ domain: 'not a domain', hostname: machine.hostname, token: machine.token }),
      400,
      'invalid_domain'
    );
  });

  void test('no_policy_context and classroom_unrestricted', async () => {
    const loose = await addMachine(null);
    refused(
      await submit({ domain: 'a.example', hostname: loose.hostname, token: loose.token }),
      404,
      'no_policy_context'
    );
    const free = await addMachine(await addClassroom());
    refused(
      await submit({ domain: 'a.example', hostname: free.hostname, token: free.token }),
      400,
      'classroom_unrestricted'
    );
  });

  void test('a submitted request names the machine, classroom, group and request', async () => {
    const classroomId = await addClassroom({ defaultGroupId: GROUP });
    const machine = await addMachine(classroomId);
    const answer = await submit({
      domain: 'wanted.example',
      hostname: machine.hostname,
      token: machine.token,
    });
    assert.equal(answer.status, 200, answer.body);
    const { id } = JSON.parse(answer.body) as { id: string };
    assert.deepEqual(
      [
        answer.line['openpath.machine.id'],
        answer.line['openpath.classroom.id'],
        answer.line['openpath.group.id'],
        answer.line['openpath.request.id'],
      ],
      [machine.id, classroomId, GROUP, id]
    );
  });

  void test('registration refusals, then the ids of the registered machine', async () => {
    const register = (token: string | null, body: unknown): Promise<Answer> =>
      send('/api/machines/register', {
        method: 'POST',
        headers: headers(null, token === null ? {} : bearer(token)),
        body: JSON.stringify(body),
      });
    const classroomId = await addClassroom();
    const enrollment = generateEnrollmentToken(classroomId);

    refused(await register(null, {}), 401, 'missing_registration_token');
    refused(await register(enrollment, {}), 400, 'hostname_required');
    refused(
      await register(enrollment, { hostname: 'pc', classroomId: 'another' }),
      403,
      'enrollment_token_mismatch'
    );
    refused(await register('nope', { hostname: 'pc' }), 403, 'invalid_registration_token');

    await setupStorage.saveSetupData({
      registrationToken: 'rr-registration',
      setupCompletedAt: new Date().toISOString(),
      setupByUserId: 'rr-admin',
    });
    refused(await register('rr-registration', { hostname: 'pc' }), 400, 'classroom_name_required');
    refused(
      await register('rr-registration', { hostname: 'pc', classroomName: 'nope' }),
      404,
      'classroom_not_found'
    );

    const registered = await register(enrollment, { hostname: 'pc' });
    assert.equal(registered.status, 200, registered.body);
    const [machine] = await db
      .select({ id: schema.machines.id })
      .from(schema.machines)
      .where(eq(schema.machines.classroomId, classroomId));
    assert.deepEqual(
      [registered.line['openpath.machine.id'], registered.line['openpath.classroom.id']],
      [machine?.id, classroomId]
    );

    const overTrpc = await send('/trpc/classrooms.registerMachine', {
      method: 'POST',
      headers: headers(null, bearer(enrollment)),
      body: JSON.stringify({ hostname: 'pc-2', classroomId }),
    });
    assert.equal(overTrpc.status, 200, overTrpc.body);
    assert.equal(overTrpc.line['openpath.classroom.id'], classroomId);
    assert.equal(typeof overTrpc.line['openpath.machine.id'], 'string');

    refused(
      await send('/trpc/classrooms.registerMachine', {
        method: 'POST',
        headers: headers(null, bearer(generateEnrollmentToken('nope'))),
        body: JSON.stringify({ hostname: 'pc' }),
      }),
      404,
      'classroom_not_found'
    );
    refused(
      await send('/trpc/classrooms.registerMachine', {
        method: 'POST',
        headers: headers(null, bearer(enrollment)),
        body: JSON.stringify({ hostname: 'pc', classroomId: 'another' }),
      }),
      403,
      'enrollment_token_mismatch'
    );
  });

  void test('missing_enrollment_token and invalid_enrollment_token', async () => {
    const path = '/api/agent/windows/bootstrap/manifest';
    refused(await send(path), 401, 'missing_enrollment_token');
    refused(await send(path, { headers: bearer('nope') }), 403, 'invalid_enrollment_token');
  });

  void test('app requests: never approvable, invalid, unknown, without classroom', async () => {
    const machine = await addMachine(await addClassroom({ defaultGroupId: GROUP }));
    const submitApp = (token: string, body: unknown): Promise<Answer> =>
      send('/api/machines/app-requests', {
        method: 'POST',
        headers: headers(null, bearer(token)),
        body: JSON.stringify(body),
      });
    const app = {
      publisherName: 'O=EXAMPLE, L=TOWN, C=ES',
      productName: 'GOOGLE CHROME',
      displayName: 'Browser',
      sampleBinary: 'browser.exe',
    };

    refused(await submitApp(machine.token, app), 403, 'app_never_approvable');
    refused(await submitApp(machine.token, {}), 400, 'invalid_app_request');
    refused(
      await send('/api/machines/app-requests/nope', { headers: bearer(machine.token) }),
      404,
      'app_request_not_found'
    );
    const loose = await addMachine(null);
    refused(
      await submitApp(loose.token, { ...app, productName: 'PAINTING TOOL' }),
      404,
      'machine_without_classroom'
    );
    refused(
      await send('/api/machines/client-config', { headers: bearer(loose.token) }),
      404,
      'machine_without_classroom'
    );
  });

  void test('health reports', async () => {
    const machine = await addMachine(await addClassroom());
    const report = (token: string | null, hostname: string): Promise<Answer> =>
      send('/trpc/healthReports.submit', {
        method: 'POST',
        headers: headers(null, token === null ? {} : bearer(token)),
        body: JSON.stringify({ hostname, status: 'HEALTHY' }),
      });

    refused(await report(null, machine.hostname), 401, 'missing_machine_token');
    refused(await report('nope', machine.hostname), 401, 'invalid_machine_token');
    refused(await report(machine.token, 'another-pc'), 403, 'hostname_mismatch');

    const accepted = await report(machine.token, machine.hostname);
    assert.equal(accepted.status, 200, accepted.body);
    assert.equal(accepted.line['openpath.machine.id'], machine.id);
  });

  void test('stale_decommission_command', async () => {
    const machine = await addMachine(await addClassroom());
    refused(
      await send('/api/machines/decommission/ack', {
        method: 'POST',
        headers: headers(null, bearer(machine.token)),
        body: JSON.stringify({
          commandId: '00000000-0000-4000-8000-000000000000',
          phase: 'completed',
        }),
      }),
      400,
      'stale_decommission_command'
    );
  });

  void test('firefox_extension_unavailable', async () => {
    refused(
      await send('/api/extensions/firefox/openpath.xpi'),
      404,
      'firefox_extension_unavailable'
    );
  });
});

void describe('reason of the list a machine gets', () => {
  type Classroom = Partial<typeof schema.classrooms.$inferInsert>;
  type Arrange = (classroomId: string, machineId: string) => Promise<unknown>;

  async function listFor(
    classroom: Classroom,
    arrange: Arrange = () => Promise.resolve()
  ): Promise<{ answer: Answer; machine: { id: string; token: string }; classroomId: string }> {
    const classroomId = await addClassroom(classroom);
    const machine = await addMachine(classroomId);
    await arrange(classroomId, machine.id);
    return { answer: await send(`/w/${machine.token}/whitelist.txt`), machine, classroomId };
  }

  const exempt = async (
    classroomId: string,
    machineId: string,
    groupId: string | null
  ): Promise<void> => {
    await db.insert(schema.machineExemptions).values({
      id: unique('rr-exemption'),
      machineId,
      classroomId,
      groupId,
      source: 'operational',
      reason: 'check',
      expiresAt: new Date(Date.now() + HOUR),
    });
  };

  const exemptTo =
    (groupId: string | null): Arrange =>
    (classroomId, machineId) =>
      exempt(classroomId, machineId, groupId);

  const inClass: Arrange = (classroomId) => addRunningClass(classroomId);

  const cases: [string, Classroom, Arrange?][] = [
    ['grouped:manual', { activeGroupId: GROUP }],
    ['grouped:schedule', {}, inClass],
    ['grouped:default', { defaultGroupId: GROUP }],
    ['grouped:exemption', {}, exemptTo(GROUP)],
    ['unrestricted:manual', { activeUnrestricted: true }],
    ['unrestricted:none', {}],
    ['unrestricted:exemption', { defaultGroupId: GROUP }, exemptTo(null)],
  ];

  for (const [reason, classroom, arrange] of cases) {
    void test(reason, async () => {
      const { answer, machine, classroomId } = await listFor(classroom, arrange);
      assert.deepEqual(
        [
          answer.status,
          answer.line['openpath.result.reason'],
          answer.line['openpath.machine.id'],
          answer.line['openpath.classroom.id'],
          answer.line['openpath.group.id'],
          answer.line.level,
        ],
        [
          200,
          reason,
          machine.id,
          classroomId,
          reason.startsWith('grouped') ? GROUP : undefined,
          'info',
        ]
      );
    });
  }

  void test('a 304 says it too', async () => {
    const machine = await addMachine(await addClassroom({ defaultGroupId: GROUP }));
    const first = await fetch(`${base}/w/${machine.token}/whitelist.txt`);
    const etag = first.headers.get('etag') ?? '';
    await first.arrayBuffer();
    const again = await send(`/w/${machine.token}/whitelist.txt`, {
      headers: { 'if-none-match': etag, 'cache-control': 'max-age=0' },
    });
    refused(again, 304, 'grouped:default');
  });

  void test('no_policy_context', async () => {
    const machine = await addMachine(null);
    refused(await send(`/w/${machine.token}/whitelist.txt`), 200, 'no_policy_context');
  });

  void test('unknown_machine_token', async () => {
    refused(await send('/w/never-issued/whitelist.txt'), 403, 'unknown_machine_token');
    refused(await send('/w/whitelist.txt'), 403, 'unknown_machine_token');
  });

  void test('removed_machine_token', async () => {
    const classroomId = await addClassroom();
    const machine = await addMachine(classroomId);
    const removed = await mutate('classrooms.deleteMachine', { hostname: machine.hostname });
    assert.equal(removed.status, 200, removed.body);
    refused(await send(`/w/${machine.token}/whitelist.txt`), 200, 'removed_machine_token');
  });
});

void describe('ids of an event stream', () => {
  void test('names the machine, classroom and group', async () => {
    const classroomId = await addClassroom({ defaultGroupId: GROUP });
    const machine = await addMachine(classroomId);
    const [line] = await requestLines(async () => {
      const stop = new AbortController();
      const response = await fetch(`${base}/api/machines/events`, {
        headers: bearer(machine.token),
        signal: stop.signal,
      });
      assert.equal(response.status, 200);
      await response.body?.getReader().read();
      stop.abort();
    });

    assert.deepEqual(
      [
        line?.['openpath.machine.id'],
        line?.['openpath.classroom.id'],
        line?.['openpath.group.id'],
        line?.['openpath.sse.close_reason'],
      ],
      [machine.id, classroomId, GROUP, 'client_closed']
    );
  });
});
