import { after, before, describe, test } from 'node:test';
import assert from 'node:assert';
import { randomUUID } from 'node:crypto';

import { config, setConfigForTests } from '../src/config.js';
import { db, healthReports, machines, schedules, users } from '../src/db/index.js';
import { pool } from '../src/db/pool.js';
import type {
  ClassroomUser,
  ClassroomWithMachines,
} from '../src/services/classroom-service-shared.js';
import { listClassrooms } from '../src/services/classroom-query.service.js';
import {
  type ClassroomsTestHarness,
  startClassroomsTestHarness,
  uniqueClassroomName,
} from './classrooms-test-harness.js';
import { assertStatus, bearerAuth, parseTRPC } from './test-utils.js';

let harness: ClassroomsTestHarness | undefined;

const LIST_NOW = new Date('2026-12-04T09:42:00.000Z');

function adminUser(): ClassroomUser {
  return {
    sub: 'list-admin',
    email: 'list-admin@test.local',
    name: 'List Admin',
    roles: [{ role: 'admin', groupIds: [] }],
    type: 'access',
  };
}

function teacherUser(groupIds: string[]): ClassroomUser {
  return {
    sub: 'list-teacher',
    email: 'list-teacher@test.local',
    name: 'List Teacher',
    roles: [{ role: 'teacher', groupIds }],
    type: 'access',
  };
}

let teacherSeq = 0;
async function insertTeacher(name: string): Promise<string> {
  teacherSeq += 1;
  const id = `list-teacher-${String(teacherSeq)}-${randomUUID().slice(0, 8)}`;
  await db.insert(users).values({
    id,
    email: `${id}@test.local`,
    name,
  });
  return id;
}

let machineSeq = 0;
async function insertMachineRow(params: {
  classroomId: string;
  lastSeen: Date;
  decommission?: boolean;
}): Promise<string> {
  machineSeq += 1;
  const hostname = `list-pc-${String(machineSeq)}-${randomUUID().slice(0, 8)}`;
  await db.insert(machines).values({
    id: `machine-${randomUUID().slice(0, 12)}`,
    hostname,
    reportedHostname: hostname,
    classroomId: params.classroomId,
    lastSeen: params.lastSeen,
    ...(params.decommission
      ? {
          decommissionCommandId: `decommission-${randomUUID()}`,
          decommissionRequestedAt: params.lastSeen,
        }
      : {}),
  });
  return hostname;
}

async function insertHealthReport(params: {
  hostname: string;
  status?: string;
  reportedAt?: Date;
  reasonCodes?: string[] | null;
  firewallActive?: number | null;
  dnsResolving?: number | null;
}): Promise<void> {
  await db.insert(healthReports).values({
    hostname: params.hostname,
    status: params.status ?? 'DEGRADED',
    actions: 'watchdog_ok',
    reasonCodes: params.reasonCodes === undefined ? ['watchdog_stale'] : params.reasonCodes,
    firewallActive: params.firewallActive === undefined ? 1 : params.firewallActive,
    dnsResolving: params.dnsResolving === undefined ? 0 : params.dnsResolving,
    reportedAt: params.reportedAt ?? new Date(LIST_NOW.getTime() - 60_000),
  });
}

async function insertWeeklySchedule(params: {
  classroomId: string;
  teacherId: string;
  groupId: string;
  dayOfWeek?: number;
  startTime?: string;
  endTime?: string;
}): Promise<void> {
  await db.insert(schedules).values({
    classroomId: params.classroomId,
    teacherId: params.teacherId,
    groupId: params.groupId,
    dayOfWeek: params.dayOfWeek ?? 5,
    startTime: params.startTime ?? '08:30:00',
    endTime: params.endTime ?? '11:25:00',
    recurrence: 'weekly',
  });
}

async function insertOneOffSchedule(params: {
  classroomId: string;
  teacherId: string;
  groupId: string;
  startAt: Date;
  endAt: Date;
}): Promise<void> {
  await db.insert(schedules).values({
    classroomId: params.classroomId,
    teacherId: params.teacherId,
    groupId: params.groupId,
    dayOfWeek: null,
    startTime: null,
    endTime: null,
    startAt: params.startAt,
    endAt: params.endAt,
    recurrence: 'one_off',
  });
}

async function countListQueries(
  user: ClassroomUser | undefined,
  now: Date
): Promise<{ result: ClassroomWithMachines[]; queries: number }> {
  const queryPool = pool as unknown as { query: (...args: unknown[]) => Promise<unknown> };
  const originalQuery = queryPool.query;
  let queries = 0;
  queryPool.query = (...args: unknown[]): Promise<unknown> => {
    queries += 1;
    return originalQuery.apply(pool, args as Parameters<typeof pool.query>);
  };
  try {
    const result = await listClassrooms(user, now);
    return { result, queries };
  } finally {
    queryPool.query = originalQuery;
  }
}

function getHarness(): ClassroomsTestHarness {
  assert.ok(harness, 'Classrooms harness should be initialized');
  return harness;
}

void describe('Classroom management - CRUD', () => {
  before(async () => {
    harness = await startClassroomsTestHarness();
  });

  after(async () => {
    await harness?.close();
    harness = undefined;
  });

  void describe('classroom list current class and machine health', () => {
    let originalConfig: typeof config | undefined;

    before(() => {
      originalConfig = config;
      setConfigForTests({ ...config, scheduleTimeZone: 'Europe/Madrid' });
    });

    after(() => {
      if (originalConfig) {
        setConfigForTests(originalConfig);
      }
    });

    void test('uses the same number of queries for 1 and 10 classrooms', async () => {
      const first = await getHarness().createClassroom({
        name: uniqueClassroomName('query-count-1'),
      });
      const teacherId = await insertTeacher('Query Teacher');
      await insertWeeklySchedule({
        classroomId: first.id,
        teacherId,
        groupId: getHarness().cienciasGroupId,
      });
      const firstHostname = await insertMachineRow({
        classroomId: first.id,
        lastSeen: new Date(LIST_NOW.getTime() - 60_000),
      });
      await insertHealthReport({ hostname: firstHostname });

      const small = await countListQueries(adminUser(), LIST_NOW);
      assert.ok(small.queries > 0);

      for (let i = 0; i < 9; i += 1) {
        const room = await getHarness().createClassroom({
          name: uniqueClassroomName(`query-count-${String(i + 2)}`),
        });
        await insertWeeklySchedule({
          classroomId: room.id,
          teacherId,
          groupId: getHarness().cienciasGroupId,
        });
        const machinesInRoom = i === 0 ? 11 : 6;
        for (let j = 0; j < machinesInRoom; j += 1) {
          const hostname = await insertMachineRow({
            classroomId: room.id,
            lastSeen: new Date(LIST_NOW.getTime() - 60_000),
          });
          if (j === 0) {
            await insertHealthReport({ hostname });
          }
        }
      }

      const large = await countListQueries(adminUser(), LIST_NOW);
      assert.strictEqual(large.queries, small.queries);
      assert.strictEqual(large.result.length, 10);
    });

    void test('admin receives the current weekly class end in the schedule timezone', async () => {
      const room = await getHarness().createClassroom({
        name: uniqueClassroomName('weekly-class'),
      });
      const teacherId = await insertTeacher('Ana');
      await insertWeeklySchedule({
        classroomId: room.id,
        teacherId,
        groupId: getHarness().cienciasGroupId,
      });

      const classrooms = await listClassrooms(adminUser(), LIST_NOW);
      const listed = classrooms.find((classroom) => classroom.id === room.id);
      assert.ok(listed);
      assert.deepStrictEqual(listed.currentClass, {
        teacherName: 'Ana',
        endsAt: '2026-12-04T10:25:00.000Z',
      });
    });

    void test('admin receives the end of an active one-off class', async () => {
      const room = await getHarness().createClassroom({
        name: uniqueClassroomName('one-off-class'),
      });
      const teacherId = await insertTeacher('Luis');
      await insertOneOffSchedule({
        classroomId: room.id,
        teacherId,
        groupId: getHarness().cienciasGroupId,
        startAt: new Date('2026-12-04T09:00:00.000Z'),
        endAt: new Date('2026-12-04T11:30:00.000Z'),
      });

      const classrooms = await listClassrooms(adminUser(), LIST_NOW);
      const listed = classrooms.find((classroom) => classroom.id === room.id);
      assert.ok(listed);
      assert.deepStrictEqual(listed.currentClass, {
        teacherName: 'Luis',
        endsAt: '2026-12-04T11:30:00.000Z',
      });
    });

    void test('one-off class wins over an overlapping weekly class', async () => {
      const room = await getHarness().createClassroom({
        name: uniqueClassroomName('one-off-over-weekly'),
      });
      const weeklyTeacher = await insertTeacher('Weekly Teacher');
      const oneOffTeacher = await insertTeacher('OneOff Teacher');
      await insertWeeklySchedule({
        classroomId: room.id,
        teacherId: weeklyTeacher,
        groupId: getHarness().cienciasGroupId,
      });
      await insertOneOffSchedule({
        classroomId: room.id,
        teacherId: oneOffTeacher,
        groupId: getHarness().cienciasGroupId,
        startAt: new Date('2026-12-04T09:00:00.000Z'),
        endAt: new Date('2026-12-04T11:30:00.000Z'),
      });

      const classrooms = await listClassrooms(adminUser(), LIST_NOW);
      const listed = classrooms.find((classroom) => classroom.id === room.id);
      assert.ok(listed);
      assert.deepStrictEqual(listed.currentClass, {
        teacherName: 'OneOff Teacher',
        endsAt: '2026-12-04T11:30:00.000Z',
      });
    });

    void test('admin receives currentClass null when there is no class', async () => {
      const room = await getHarness().createClassroom({
        name: uniqueClassroomName('no-class'),
      });

      const classrooms = await listClassrooms(adminUser(), LIST_NOW);
      const listed = classrooms.find((classroom) => classroom.id === room.id);
      assert.ok(listed);
      assert.ok('currentClass' in listed);
      assert.strictEqual(listed.currentClass, null);
    });

    void test('weekly class is not active on the weekend', async () => {
      const room = await getHarness().createClassroom({
        name: uniqueClassroomName('weekend-class'),
      });
      const teacherId = await insertTeacher('Weekend Teacher');
      await insertWeeklySchedule({
        classroomId: room.id,
        teacherId,
        groupId: getHarness().cienciasGroupId,
      });

      const classrooms = await listClassrooms(adminUser(), new Date('2026-12-05T10:00:00.000Z'));
      const listed = classrooms.find((classroom) => classroom.id === room.id);
      assert.ok(listed);
      assert.strictEqual(listed.currentClass, null);
    });

    void test('currentClass still reports the schedule class when a manual group is set', async () => {
      const room = await getHarness().createClassroom({
        name: uniqueClassroomName('manual-over-schedule'),
      });
      const teacherId = await insertTeacher('Marta');
      await insertWeeklySchedule({
        classroomId: room.id,
        teacherId,
        groupId: getHarness().cienciasGroupId,
      });
      await getHarness().trpcMutate(
        'classrooms.setActiveGroup',
        { id: room.id, groupId: getHarness().lenguaGroupId },
        bearerAuth(getHarness().adminToken)
      );

      const classrooms = await listClassrooms(adminUser(), LIST_NOW);
      const listed = classrooms.find((classroom) => classroom.id === room.id);
      assert.ok(listed);
      assert.strictEqual(listed.currentGroupSource, 'manual');
      assert.strictEqual(listed.currentGroupId, getHarness().lenguaGroupId);
      assert.deepStrictEqual(listed.currentClass, {
        teacherName: 'Marta',
        endsAt: '2026-12-04T10:25:00.000Z',
      });
    });

    void test('empty or whitespace teacher names become null', async () => {
      for (const name of ['   ', '']) {
        const room = await getHarness().createClassroom({
          name: uniqueClassroomName('nameless-teacher'),
        });
        const teacherId = await insertTeacher(name);
        await insertWeeklySchedule({
          classroomId: room.id,
          teacherId,
          groupId: getHarness().cienciasGroupId,
        });

        const classrooms = await listClassrooms(adminUser(), LIST_NOW);
        const listed = classrooms.find((classroom) => classroom.id === room.id);
        assert.ok(listed);
        assert.deepStrictEqual(listed.currentClass, {
          teacherName: null,
          endsAt: '2026-12-04T10:25:00.000Z',
        });
      }
    });

    void test('machine health only includes connected machines without decommission', async () => {
      const room = await getHarness().createClassroom({
        name: uniqueClassroomName('machine-health'),
      });
      const reportedAt = new Date(LIST_NOW.getTime() - 60_000);
      const withReport = await insertMachineRow({
        classroomId: room.id,
        lastSeen: reportedAt,
      });
      await insertHealthReport({
        hostname: withReport,
        status: 'DEGRADED',
        reasonCodes: ['watchdog_stale'],
        firewallActive: 1,
        dnsResolving: 0,
        reportedAt,
      });
      const withoutReport = await insertMachineRow({
        classroomId: room.id,
        lastSeen: reportedAt,
      });
      const offlineHostname = await insertMachineRow({
        classroomId: room.id,
        lastSeen: new Date(LIST_NOW.getTime() - 10 * 60_000),
      });
      await insertHealthReport({ hostname: offlineHostname, reportedAt });
      const decommissioningHostname = await insertMachineRow({
        classroomId: room.id,
        lastSeen: reportedAt,
        decommission: true,
      });
      await insertHealthReport({ hostname: decommissioningHostname, reportedAt });

      const classrooms = await listClassrooms(adminUser(), LIST_NOW);
      const listed = classrooms.find((classroom) => classroom.id === room.id);
      assert.ok(listed);
      const byHostname = new Map(listed.machines.map((machine) => [machine.hostname, machine]));
      assert.deepStrictEqual(byHostname.get(withReport)?.health, {
        status: 'DEGRADED',
        reasonCodes: ['watchdog_stale'],
        firewallActive: true,
        dnsResolving: false,
        reportedAt: reportedAt.toISOString(),
      });
      assert.ok(byHostname.has(withoutReport));
      assert.strictEqual(byHostname.get(withoutReport)?.health, null);
      assert.strictEqual(byHostname.get(offlineHostname)?.health, null);
      assert.strictEqual(byHostname.get(decommissioningHostname)?.health, null);
    });

    void test('non-admin users and internal callers do not receive currentClass or health', async () => {
      const room = await getHarness().createClassroom({
        name: uniqueClassroomName('non-admin-fields'),
      });
      const teacherId = await insertTeacher('Visible Teacher');
      await insertWeeklySchedule({
        classroomId: room.id,
        teacherId,
        groupId: getHarness().cienciasGroupId,
      });
      const hostname = await insertMachineRow({
        classroomId: room.id,
        lastSeen: new Date(LIST_NOW.getTime() - 60_000),
      });
      await insertHealthReport({ hostname });

      const teacher = teacherUser([getHarness().cienciasGroupId]);
      for (const user of [teacher, undefined]) {
        const classrooms = await listClassrooms(user, LIST_NOW);
        const listed = classrooms.find((classroom) => classroom.id === room.id);
        assert.ok(listed);
        assert.strictEqual('currentClass' in listed, false);
        assert.ok(listed.machines.length > 0);
        for (const machine of listed.machines) {
          assert.strictEqual('health' in machine, false);
          assert.strictEqual(machine.status, 'online');
        }
      }
    });
  });

  void test('classrooms.create creates a new classroom', async (): Promise<void> => {
    const name = uniqueClassroomName('informatica');
    const response = await getHarness().trpcMutate(
      'classrooms.create',
      {
        name,
        displayName: 'Aula de Informatica 3',
        defaultGroupId: getHarness().cienciasGroupId,
      },
      bearerAuth(getHarness().adminToken)
    );

    assertStatus(response, 200);
    const payload = (await parseTRPC(response)) as {
      data?: { defaultGroupId?: string; displayName?: string; name?: string };
    };
    const data = payload.data;
    assert.ok(data, 'Expected classroom payload');
    assert.strictEqual(data.name, name);
    assert.strictEqual(data.displayName, 'Aula de Informatica 3');
    assert.strictEqual(data.defaultGroupId, getHarness().cienciasGroupId);
  });

  void test('classrooms.list and classrooms.get return created classrooms', async (): Promise<void> => {
    const created = await getHarness().createClassroom({
      displayName: 'Aula de Ciencias',
      name: uniqueClassroomName('ciencias'),
    });

    const classrooms = await getHarness().getClassrooms();
    assert.ok(classrooms.some((entry) => entry.id === created.id));

    const response = await getHarness().trpcQuery(
      'classrooms.get',
      { id: created.id },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(response, 200);
    const payload = (await parseTRPC(response)) as { data?: { id?: string; machines?: unknown[] } };
    const data = payload.data;
    assert.ok(data, 'Expected classroom get payload');
    assert.strictEqual(data.id, created.id);
    assert.ok(Array.isArray(data.machines));
  });

  void test('classrooms.update accepts null to clear the default group', async (): Promise<void> => {
    const created = await getHarness().createClassroom({
      name: uniqueClassroomName('sin-grupo'),
      defaultGroupId: getHarness().cienciasGroupId,
    });

    const updateResponse = await getHarness().trpcMutate(
      'classrooms.update',
      { id: created.id, defaultGroupId: null },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(updateResponse, 200);
    const payload = (await parseTRPC(updateResponse)) as {
      data?: { defaultGroupId?: string | null };
    };
    assert.strictEqual(payload.data?.defaultGroupId, null);

    const list = await getHarness().getClassrooms();
    assert.strictEqual(list.find((room) => room.id === created.id)?.defaultGroupId, null);
  });

  void test('classrooms.setActiveGroup persists free browsing and clears it on follow/group', async (): Promise<void> => {
    const created = await getHarness().createClassroom({
      name: uniqueClassroomName('libre'),
      defaultGroupId: getHarness().cienciasGroupId,
    });

    const freeResponse = await getHarness().trpcMutate(
      'classrooms.setActiveGroup',
      { id: created.id, groupId: null, unrestricted: true },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(freeResponse, 200);
    const freePayload = (await parseTRPC(freeResponse)) as {
      data?: {
        classroom?: {
          activeGroupId?: string | null;
          activeGroupUnrestricted?: boolean;
          currentGroupId?: string | null;
          currentGroupSource?: string;
        };
      };
    };
    assert.ok(freePayload.data?.classroom, 'Expected classroom payload');
    assert.strictEqual(freePayload.data.classroom.activeGroupId, null);
    assert.strictEqual(freePayload.data.classroom.activeGroupUnrestricted, true);
    assert.strictEqual(freePayload.data.classroom.currentGroupId, null);
    assert.strictEqual(freePayload.data.classroom.currentGroupSource, 'manual');

    const getResponse = await getHarness().trpcQuery(
      'classrooms.get',
      { id: created.id },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(getResponse, 200);
    const getPayload = (await parseTRPC(getResponse)) as {
      data?: { activeGroupUnrestricted?: boolean; currentGroupId?: string | null };
    };
    assert.ok(getPayload.data, 'Expected classroom payload');
    assert.strictEqual(getPayload.data.activeGroupUnrestricted, true);
    assert.strictEqual(getPayload.data.currentGroupId, null);

    const groupResponse = await getHarness().trpcMutate(
      'classrooms.setActiveGroup',
      { id: created.id, groupId: getHarness().lenguaGroupId },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(groupResponse, 200);
    const groupPayload = (await parseTRPC(groupResponse)) as {
      data?: { classroom?: { activeGroupUnrestricted?: boolean } };
    };
    assert.ok(groupPayload.data?.classroom, 'Expected classroom payload');
    assert.strictEqual(groupPayload.data.classroom.activeGroupUnrestricted, false);

    const followResponse = await getHarness().trpcMutate(
      'classrooms.setActiveGroup',
      { id: created.id, groupId: null },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(followResponse, 200);
    const followPayload = (await parseTRPC(followResponse)) as {
      data?: { classroom?: { activeGroupUnrestricted?: boolean; currentGroupId?: string | null } };
    };
    assert.ok(followPayload.data?.classroom, 'Expected classroom payload');
    assert.strictEqual(followPayload.data.classroom.activeGroupUnrestricted, false);
    assert.strictEqual(followPayload.data.classroom.currentGroupId, getHarness().cienciasGroupId);
  });

  void test('classrooms.setActiveGroup rejects unrestricted combined with a group', async (): Promise<void> => {
    const created = await getHarness().createClassroom({
      name: uniqueClassroomName('conflicto'),
    });

    const response = await getHarness().trpcMutate(
      'classrooms.setActiveGroup',
      { id: created.id, groupId: getHarness().lenguaGroupId, unrestricted: true },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(response, 400);
  });

  void test('classrooms.setActiveGroup updates the active group', async (): Promise<void> => {
    const created = await getHarness().createClassroom({
      name: uniqueClassroomName('lengua-room'),
    });

    const updateResponse = await getHarness().trpcMutate(
      'classrooms.setActiveGroup',
      {
        id: created.id,
        groupId: getHarness().lenguaGroupId,
      },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(updateResponse, 200);

    const getResponse = await getHarness().trpcQuery(
      'classrooms.get',
      { id: created.id },
      bearerAuth(getHarness().adminToken)
    );
    assertStatus(getResponse, 200);
    const payload = (await parseTRPC(getResponse)) as { data?: { currentGroupId?: string } };
    assert.strictEqual(payload.data?.currentGroupId, getHarness().lenguaGroupId);
  });
});
