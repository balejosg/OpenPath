/**
 * Mocked tRPC reads for responsive.spec.ts: long names, many rows and every row
 * variant, so each screen is measured with the content that stresses its layout.
 * Procedures that are not listed here reach the real e2e API.
 */

import type { Page, Route } from '@playwright/test';

const HOUR = 3_600_000;
const now = Date.now();
const iso = (offsetHours: number): string => new Date(now + offsetHours * HOUR).toISOString();

export const LONG_CLASSROOM_NAME = 'Computer Science and Robotics Laboratory - Second Floor East';
export const LONG_HOSTNAME = 'lab-computer-robotics-second-floor-pc-01';
/** Machines of the long-named classroom, in the order the list shows them. */
export const MACHINE_HOSTNAMES = [
  'pc-online',
  'pc-exempt',
  LONG_HOSTNAME,
  'pc-stale',
  'pc-05',
  'pc-06',
  'pc-07',
  'pc-08',
];
const LONG_GROUP_NAME = 'Advanced Vocational Training - Web Development Allowed Sites';
export const RULES_GROUP_NAME = 'responsive-group';
export const PENDING_DOMAIN = 'interactive-simulations.science-education-platform.example';
export const RULE_ROOTS = ['example.org', 'wikipedia.org', 'school-resources.test', 'video.test'];

const group = (id: string, name: string, displayName: string, enabled = true) => ({
  id,
  name,
  displayName,
  enabled,
  whitelistCount: 1234,
  blockedSubdomainCount: 56,
  blockedPathCount: 78,
  visibility: 'private',
});

const groups = [
  group('rg-main', RULES_GROUP_NAME, 'Responsive Group'),
  group('rg-long', 'vocational-web-development', LONG_GROUP_NAME),
  group('rg-exam', 'exam-mode', 'Exam mode'),
  group('rg-off', 'retired-group', 'Retired group', false),
];

const health = (overrides: Record<string, unknown> = {}) => ({
  status: 'HEALTHY',
  reasonCodes: [] as string[],
  firewallActive: true,
  dnsResolving: true,
  reportedAt: iso(-1),
  ...overrides,
});

/** Health per MACHINE_HOSTNAMES entry; the exempt machine is checked, not a red example. */
const firstMachineHealth = [
  health({ status: 'FAIL_OPEN', reasonCodes: ['fail_open_activated'] }),
  health(),
  health({ reasonCodes: ['appcontrol_edition_not_enforced'] }),
  health(),
  null,
  null,
  null,
  null,
];

const noGroupMachines = [
  {
    id: 'rr-3-m1',
    hostname: 'pc-03',
    lastSeen: iso(-1),
    status: 'online',
  },
];

const disabledGroupMachines = [
  {
    id: 'rr-4-m1',
    hostname: 'pc-04',
    lastSeen: iso(-1),
    status: 'online',
  },
];

const absentMachines = [
  { id: 'rr-5-m1', hostname: 'pc-05-1', lastSeen: iso(-2), status: 'online' },
  { id: 'rr-5-m2', hostname: 'pc-05-2', lastSeen: iso(-3), status: 'online' },
  { id: 'rr-5-m3', hostname: 'pc-05-3', lastSeen: iso(-4), status: 'online' },
  { id: 'rr-5-m4', hostname: 'pc-05-absent', lastSeen: iso(-10 * 24), status: 'offline' },
];

const classrooms = Array.from({ length: 24 }, (_, index) => {
  const id = `rr-${String(index + 1)}`;
  const name = index === 0 ? LONG_CLASSROOM_NAME : `Room ${String(index + 1).padStart(2, '0')}`;
  const firstMachines =
    index === 0
      ? MACHINE_HOSTNAMES.map((hostname, machine) => ({
          id: `${id}-m${String(machine + 1)}`,
          hostname,
          lastSeen: iso(-1),
          status: machine === 3 ? 'stale' : machine > 5 ? 'offline' : 'online',
          health: firstMachineHealth[machine] ?? null,
          // The last row gets the longest menu and one more status line.
          ...(machine === MACHINE_HOSTNAMES.length - 1
            ? {
                decommission: {
                  state: 'pending',
                  requestedAt: iso(-1),
                  startedAt: null,
                  attempt: null,
                  failedAt: null,
                  lastError: null,
                },
              }
            : {}),
        }))
      : [];
  const machines =
    index === 0
      ? firstMachines
      : index === 2
        ? noGroupMachines
        : index === 3
          ? disabledGroupMachines
          : index === 4
            ? absentMachines
            : [];
  const groupState =
    index === 2
      ? {
          defaultGroupId: null,
          defaultGroupDisplayName: null,
          currentGroupId: null,
          currentGroupDisplayName: null,
          currentGroupSource: 'none',
        }
      : index === 3
        ? {
            defaultGroupId: 'rg-off',
            defaultGroupDisplayName: 'Retired group',
            currentGroupId: 'rg-off',
            currentGroupDisplayName: 'Retired group',
            currentGroupSource: 'default',
          }
        : {
            defaultGroupId: 'rg-long',
            defaultGroupDisplayName: LONG_GROUP_NAME,
            currentGroupId: 'rg-long',
            currentGroupDisplayName: LONG_GROUP_NAME,
            currentGroupSource: 'default',
          };
  return {
    id,
    name,
    displayName: name,
    activeGroup: null,
    activeGroupId: null,
    ...groupState,
    ...(index === 0
      ? {
          currentClass: {
            teacherName: 'Maria Fernanda Gonzalez de la Torre',
            endsAt: iso(2),
          },
        }
      : {}),
    status: index % 5 === 4 ? 'degraded' : 'operational',
    machineCount: machines.length,
    onlineMachineCount: machines.filter((machine) => machine.status === 'online').length,
    computerCount: machines.length,
    machines,
  };
});

const exemptions = [
  {
    id: 'rr-exemption',
    machineId: 'rr-1-m2',
    machineHostname: 'pc-exempt',
    classroomId: 'rr-1',
    scheduleId: null,
    groupId: 'rg-long',
    source: 'operational',
    reason: 'Practical exam for the vocational training students',
    createdBy: 'admin',
    createdAt: iso(-1),
    expiresAt: iso(2),
  },
];

const scheduleBase = {
  classroomId: 'rr-1',
  groupId: 'rg-long',
  groupDisplayName: LONG_GROUP_NAME,
  teacherId: 'rr-teacher',
  teacherName: 'Maria Fernanda Gonzalez de la Torre',
  createdAt: iso(-48),
  isMine: true,
  canEdit: true,
};

const weeklySchedules = [1, 2, 3, 4, 5].map((dayOfWeek) => ({
  ...scheduleBase,
  id: `rr-weekly-${String(dayOfWeek)}`,
  dayOfWeek,
  startTime: `${String(7 + dayOfWeek).padStart(2, '0')}:00`,
  endTime: `${String(9 + dayOfWeek).padStart(2, '0')}:00`,
  recurrence: 'weekly',
}));

/** Local time on a later day, whatever the hour of the run. */
const atLocalHour = (daysAhead: number, hour: number): string => {
  const date = new Date(now);
  date.setDate(date.getDate() + daysAhead);
  date.setHours(hour, 0, 0, 0);
  return date.toISOString();
};

// After the last weekly slot (14:00): the API rejects overlapping schedules, and
// an overlapping block would cover the actions of the weekly one.
const oneOffSchedules = [1, 2, 3].map((daysAhead) => ({
  ...scheduleBase,
  id: `rr-oneoff-${String(daysAhead)}`,
  startAt: atLocalHour(daysAhead, 15),
  endAt: atLocalHour(daysAhead, 17),
  recurrence: 'one_off',
}));

export const LONG_COMMENT =
  'Requested by the science department for the second term project; review again before the exams.';

const rule = (index: number, type: string, value: string, enabled = true, comment = '') => ({
  id: `rr-rule-${String(index)}`,
  groupId: 'rg-main',
  type,
  value,
  enabled,
  comment: comment === '' ? null : comment,
  createdAt: iso(-index),
  expiresAt: null,
  untilClassEnds: false,
});

const rules = [
  rule(1, 'whitelist', 'example.org'),
  rule(2, 'whitelist', 'documentation.example.org', true, LONG_COMMENT),
  rule(3, 'blocked_subdomain', 'ads.example.org'),
  rule(4, 'blocked_path', 'example.org/forum/threads/a-very-long-thread-identifier-about-games'),
  rule(5, 'whitelist', 'wikipedia.org'),
  rule(6, 'allowed_path', 'wikipedia.org/wiki/Photosynthesis', true, LONG_COMMENT),
  rule(7, 'whitelist', 'school-resources.test', false),
  rule(8, 'blocked_subdomain', 'chat.school-resources.test'),
  rule(9, 'blocked_path', 'school-resources.test/profile/*', false, LONG_COMMENT),
  rule(10, 'whitelist', 'video.test'),
  rule(11, 'allowed_path', 'video.test/watch/lesson-01'),
  rule(12, 'blocked_path', '*/*game*'),
];

/** Larger than one page, so the pagination bar is on screen. */
const RULE_TOTAL = 120;

const groupedRules = RULE_ROOTS.map((root) => {
  const own = rules.filter((r) => r.value.split('/')[0]?.endsWith(root) ?? false);
  return {
    root,
    rules: own,
    status: own.some((r) => r.type.startsWith('blocked')) ? 'mixed' : 'allowed',
  };
});

const users = Array.from({ length: 12 }, (_, index) => ({
  id: `rr-user-${String(index + 1)}`,
  name: `Maria Fernanda Gonzalez de la Torre ${String(index + 1)}`,
  email: `maria.fernanda.gonzalez.de.la.torre.${String(index + 1)}@secondary-school.example.org`,
  isActive: index % 4 !== 3,
  roles: (['admin', 'teacher', 'student'] as const)
    .slice(0, (index % 3) + 1)
    .reverse()
    .map((role) => ({ role, groupIds: [] })),
}));

/** Users whose names and addresses are of everyday length, the longest of them included. */
export const EVERYDAY_USERS = [
  'Ana Ruiz',
  'Carlos Martin',
  'Lucia Fernandez',
  'Maria del Carmen Rodriguez',
].map((name, index) => ({
  id: `rr-user-${String(index + 1)}`,
  name,
  email: `${name.toLowerCase().split(' ').slice(-2).join('.')}@school.example.org`,
  isActive: index % 4 !== 3,
  roles: (['admin', 'teacher', 'student'] as const)
    .slice(0, (index % 3) + 1)
    .map((role) => ({ role, groupIds: [] })),
}));

const domainRequest = (
  index: number,
  status: 'pending' | 'approved' | 'rejected',
  domain: string
) => ({
  id: `rr-request-${String(index)}`,
  domain,
  reason: 'We need this site for the practical activity of the second term.',
  requesterEmail: 'maria.fernanda.gonzalez.de.la.torre@secondary-school.example.org',
  groupId: 'rg-long',
  source: 'firefox-extension',
  machineHostname: LONG_HOSTNAME,
  originHost: 'classroom-portal.example.org',
  blockCause: { kind: 'not_allowed' },
  access:
    status === 'approved'
      ? {
          state: 'allowed',
          // A rule for the whole site lets a subdomain in, so removing its access asks first.
          rules: [domain.replace(/^media\./, '')],
          expiresAt: null,
          untilClassEnds: false,
        }
      : { state: 'none', rules: [], expiresAt: null, untilClassEnds: false },
  classDurationAvailable: true,
  status,
  createdAt: iso(-index),
  updatedAt: iso(-index),
  resolvedAt: status === 'pending' ? null : iso(-index),
  resolvedBy: status === 'pending' ? null : 'maria.fernanda.gonzalez.de.la.torre',
});

const requests = [
  domainRequest(1, 'pending', PENDING_DOMAIN),
  domainRequest(2, 'pending', 'khan.example'),
  domainRequest(3, 'pending', 'a.example'),
  domainRequest(4, 'approved', 'media.encyclopedia-for-students.example'),
  domainRequest(5, 'approved', 'maps.example'),
  domainRequest(6, 'rejected', 'free-online-games-and-videos.example'),
];

const appRequests = [
  {
    id: 'rr-app-request',
    classroomId: 'rr-1',
    publisherName: 'O=EDUCATIONAL SOFTWARE FOUNDATION',
    publisherOrganization: 'Educational Software Foundation International',
    productName: 'Interactive Robotics Programming Environment',
    displayName: 'Robotics Programming Environment 2026',
    sampleBinary: 'interactive-robotics-programming-environment-setup.exe',
    reason: 'Needed for the robotics practice.',
    clientVersion: '1.0.0',
    status: 'pending',
    requestCount: 3,
    machineHostnames: [LONG_HOSTNAME, 'pc-online', 'pc-exempt'],
    createdAt: iso(-2),
    updatedAt: iso(-2),
    resolvedAt: null,
    resolvedBy: null,
    resolutionNote: null,
    interpreterWarning: true,
  },
];

const approvedApps = [1, 2].map((index) => ({
  id: `rr-app-${String(index)}`,
  classroomId: 'rr-1',
  publisherName: 'O=EDUCATIONAL SOFTWARE FOUNDATION',
  publisherOrganization: 'Educational Software Foundation International',
  productName: `Scientific Graphing Calculator ${String(index)}`,
  approvedBy: 'maria.fernanda.gonzalez.de.la.torre@secondary-school.example.org',
  approvedAt: iso(-24),
  sourceRequestId: null,
  interpreterWarning: index === 1,
}));

type Input = Record<string, unknown>;

function filterRules(input: Input) {
  return rules.filter(
    (r) =>
      (input.type === undefined || r.type === input.type) &&
      (input.enabled === undefined || r.enabled === input.enabled)
  );
}

const reads: Record<string, (input: Input) => unknown> = {
  'classrooms.list': () => classrooms,
  'classrooms.listExemptions': () => ({ exemptions }),
  'classrooms.listFavorites': () => ({ classroomIds: ['rr-2'] }),
  'classrooms.listApprovedApps': () => approvedApps,
  'classrooms.listAppRequests': () => appRequests,
  'classrooms.getVmInternet': () => ({
    classroomId: 'rr-1',
    blockedByDefault: true,
    allowedUntil: null,
    effective: 'blocked',
    classActive: true,
    classEndAvailable: true,
    machines: {
      total: 8,
      blocked: 5,
      allowed: 0,
      withoutVirtualBox: 1,
      pending: ['pc-07'],
      failed: ['pc-08'],
      unconfirmed: 1,
    },
  }),
  'enrollmentPin.getActivePin': () => ({
    active: false,
    pin: null,
    expiresAt: null,
    useCount: 0,
  }),
  'schedules.getByClassroom': () => ({ schedules: weeklySchedules, oneOffSchedules }),
  'groups.list': () => groups,
  'groups.deletionStatus': () => ({ canDelete: true, usages: [] }),
  'groups.libraryList': () =>
    groups.slice(0, 2).map((g) => ({ ...g, visibility: 'instance_public' })),
  'groups.listRules': (input) => filterRules(input),
  'groups.listRulesPaginated': (input) => ({ rules: filterRules(input), total: RULE_TOTAL }),
  'groups.listRulesGrouped': () => ({
    groups: groupedRules,
    totalGroups: RULE_TOTAL,
    totalRules: RULE_TOTAL,
  }),
  'users.list': () => users,
  'requests.list': (input) =>
    requests.filter((r) => input.status === undefined || r.status === input.status),
  'requests.stats': () => ({ total: 6, pending: 3, approved: 2, rejected: 1 }),
  'requests.listGroups': () => groups.map((g) => ({ id: g.id, name: g.name, path: g.name })),
};

async function fulfillTrpc(route: Route, mocks: typeof reads): Promise<void> {
  const url = new URL(route.request().url());
  const procedures = (url.pathname.split('/trpc/')[1] ?? '').split(',');
  if (route.request().method() !== 'GET' || !procedures.some((name) => name in mocks)) {
    await route.fallback();
    return;
  }

  const batched = url.searchParams.get('batch') === '1';
  const parsed = JSON.parse(url.searchParams.get('input') ?? '{}') as Record<string, Input>;
  const inputFor = (index: number): Input =>
    (batched ? parsed[String(index)] : (parsed as Input)) ?? {};
  const mocked = (name: string, index: number) => {
    const read = mocks[name];
    return read ? { result: { data: read(inputFor(index)) } } : undefined;
  };

  if (procedures.every((name) => name in mocks)) {
    const body = procedures.map(mocked);
    await route.fulfill({ json: batched ? body : body[0] });
    return;
  }

  // A batch that mixes mocked and real procedures: keep the real entries and
  // replace the whole mocked ones (the API answers errors for the made-up ids).
  const response = await route.fetch();
  const real = (await response.json()) as unknown[];
  await route.fulfill({
    status: 200,
    json: procedures.map((name, index) => mocked(name, index) ?? real[index]),
  });
}

export async function mockResponsiveData(page: Page, overrides: typeof reads = {}): Promise<void> {
  const mocks = { ...reads, ...overrides };
  await page.route(/\/trpc\//, (route) => fulfillTrpc(route, mocks));
}

/** Names with nowhere to break: what a table or a card cannot wrap between words. */
export const UNBROKEN_NAMES = {
  domain: `${'interactivesimulationsforscience'.repeat(2)}.example`,
  hostname: `${'labcomputerrobotics'.repeat(2)}pc01`,
  group: 'advancedvocationaltrainingwebdevelopment',
};

export const unbrokenRequestReads: typeof reads = {
  'requests.list': (input) =>
    requests
      .filter((r) => input.status === undefined || r.status === input.status)
      .map((r) => ({
        ...r,
        domain: `${r.status === 'pending' ? r.id : 'done'}.${UNBROKEN_NAMES.domain}`,
        groupId: UNBROKEN_NAMES.group,
        machineHostname: UNBROKEN_NAMES.hostname,
      })),
  'requests.listGroups': () => [
    { id: 'rg-long', name: UNBROKEN_NAMES.group, path: UNBROKEN_NAMES.group },
  ],
};

/** What the app shows before the first classroom and the first group. */
export const emptyReads: typeof reads = {
  'classrooms.list': () => [],
  'groups.list': () => [],
};

/** A Wednesday of the mocked week, in the middle of that day's class. */
export const TEACHER_NOW = new Date(2026, 9, 7, 10, 30);

const atTeacherDay = (hour: number): string => new Date(2026, 9, 7, hour).toISOString();

/** The session of a teacher, as the app stores it. */
export const TEACHER_USER = {
  id: scheduleBase.teacherId,
  email: 'maria.fernanda.gonzalez.de.la.torre@secondary-school.example.org',
  name: scheduleBase.teacherName,
  roles: [{ role: 'teacher', groupIds: groups.map((g) => g.id) }],
};

export const teacherReads: typeof reads = {
  'auth.me': () => ({ user: TEACHER_USER }),
  // The first two groups are the teacher's own.
  'groups.list': () =>
    groups.map((g, index) => (index < 2 ? { ...g, ownerUserId: TEACHER_USER.id } : g)),
  'classrooms.listExemptions': () => ({
    exemptions: exemptions.map((e) => ({ ...e, expiresAt: atTeacherDay(12) })),
  }),
  'schedules.listMine': () => ({
    schedules: weeklySchedules,
    // Later the same day, so the today panel also lists what comes next.
    oneOffSchedules: [
      { ...oneOffSchedules[0], startAt: atTeacherDay(14), endAt: atTeacherDay(15) },
    ],
  }),
};

/** The first classroom follows its schedule; the second was taken by hand. */
export const teacherClassInProgressReads: typeof reads = {
  ...teacherReads,
  'classrooms.list': () =>
    classrooms.map((classroom) => {
      if (classroom.id === 'rr-1') return { ...classroom, currentGroupSource: 'schedule' };
      if (classroom.id !== 'rr-2') return classroom;
      return {
        ...classroom,
        activeGroupId: 'rg-exam',
        currentGroupId: 'rg-exam',
        currentGroupDisplayName: 'Exam mode',
        currentGroupSource: 'manual',
      };
    }),
};
