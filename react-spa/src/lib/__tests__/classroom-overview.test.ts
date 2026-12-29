import { describe, expect, it } from 'vitest';
import { buildClassroomOverview } from '../classroom-overview';
import type { ClassroomListModel } from '../classrooms';

const NOW = Date.UTC(2026, 11, 29, 12, 0, 0);
const DAY = 24 * 60 * 60_000;
const HOUR = 60 * 60_000;
const ACTIVE_GROUPS = [{ id: 'g-on', name: 'Activo' }];

type Machine = NonNullable<ClassroomListModel['machines']>[number];

function machine(
  hostname: string,
  lastSeen: string | null,
  decommission?: Machine['decommission']
): Machine {
  return {
    id: hostname,
    hostname,
    lastSeen,
    status: 'online',
    ...(decommission !== undefined ? { decommission } : {}),
  };
}

function classroom(overrides: Partial<ClassroomListModel> = {}): ClassroomListModel {
  return {
    id: 'c1',
    name: 'Aula 1',
    displayName: 'Aula 1',
    defaultGroupId: null,
    defaultGroupDisplayName: null,
    machineCount: 0,
    activeGroupId: null,
    activeGroupUnrestricted: false,
    currentGroupId: null,
    currentGroupDisplayName: null,
    currentGroupSource: null,
    status: 'operational',
    onlineMachineCount: 0,
    machines: [],
    ...overrides,
  };
}

function baseInput(
  overrides: Partial<Parameters<typeof buildClassroomOverview>[0]> = {}
): Parameters<typeof buildClassroomOverview>[0] {
  return {
    classrooms: [],
    groups: [],
    pendingPageRequests: 0,
    appRequests: [],
    now: NOW,
    locale: 'es',
    ...overrides,
  };
}

const iso = (ms: number): string => new Date(ms).toISOString();

describe('buildClassroomOverview', () => {
  describe('navigation kinds', () => {
    it('reports an active group with its label and source', () => {
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              id: 'c1',
              name: 'Aula 1',
              displayName: '',
              defaultGroupId: 'g1',
              currentGroupId: 'g1',
              currentGroupSource: 'default',
              machineCount: 2,
              onlineMachineCount: 1,
            }),
          ],
          groups: [{ id: 'g1', name: 'Primaria', displayName: 'Descripción del grupo' }],
        })
      );

      expect(result.rows).toEqual([
        expect.objectContaining({
          classroomId: 'c1',
          name: 'Aula 1',
          machineCount: 2,
          onlineMachineCount: 1,
          navigation: { kind: 'group', groupName: 'Primaria', source: 'default' },
        }),
      ]);
      expect(result.notices).toEqual([]);
    });

    it('uses the inferred source when the API does not send currentGroupSource', () => {
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              currentGroupId: 'g1',
              currentGroupSource: null,
              activeGroupId: 'g1',
            }),
          ],
          groups: [{ id: 'g1', name: 'Manual' }],
        })
      );

      expect(result.rows[0]?.navigation).toEqual({
        kind: 'group',
        groupName: 'Manual',
        source: 'manual',
      });
    });

    it('handles manual unrestricted browsing without a notice', () => {
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              id: 'c1',
              activeGroupUnrestricted: true,
              currentGroupId: null,
              machineCount: 10,
            }),
          ],
        })
      );

      expect(result.rows[0]?.navigation).toEqual({
        kind: 'manual-unrestricted',
        groupName: null,
        source: 'manual',
      });
      expect(result.notices).toEqual([]);
      expect(result.manualUnrestrictedCount).toBe(1);
    });

    it('reports no-group with machines and stays quiet without machines', () => {
      const withMachines = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({ id: 'c1', machineCount: 3, currentGroupSource: 'none' }),
            classroom({ id: 'c2', name: 'Aula 2', machineCount: 0 }),
          ],
        })
      );

      expect(withMachines.rows.map((row) => row.navigation.kind)).toEqual(['no-group', 'no-group']);
      expect(withMachines.notices).toEqual([
        { kind: 'no-group', classroomId: 'c1', classroomName: 'Aula 1' },
      ]);
    });

    it('reports disabled groups with machines and stays quiet without machines', () => {
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              id: 'c1',
              currentGroupId: 'g-off',
              machineCount: 2,
            }),
            classroom({
              id: 'c2',
              name: 'Aula 2',
              currentGroupId: 'g-off',
              machineCount: 0,
            }),
          ],
          groups: [
            {
              id: 'g-off',
              name: 'FP',
              displayName: 'Formación Profesional',
              enabled: false,
            },
          ],
        })
      );

      expect(result.rows[0]?.navigation).toEqual({
        kind: 'disabled-group',
        groupName: 'FP',
        source: 'schedule',
      });
      expect(result.notices).toEqual([
        {
          kind: 'disabled-group',
          classroomId: 'c1',
          classroomName: 'Aula 1',
          groupName: 'FP',
        },
      ]);
    });

    it('reports an unknown group without a notice and counts it when groups is known', () => {
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              id: 'c1',
              currentGroupId: 'missing',
              currentGroupDisplayName: 'Grupo antiguo',
              machineCount: 5,
            }),
            classroom({
              id: 'c2',
              name: 'Aula 2',
              currentGroupId: 'missing',
              currentGroupDisplayName: '',
              machineCount: 5,
            }),
          ],
          groups: [],
        })
      );

      expect(result.rows[0]?.navigation).toEqual({
        kind: 'unknown-group',
        groupName: 'Grupo antiguo',
        source: 'schedule',
      });
      expect(result.rows[1]?.navigation).toEqual({
        kind: 'unknown-group',
        groupName: null,
        source: 'schedule',
      });
      expect(result.notices).toEqual([]);
      expect(result.unverifiedGroupCount).toBe(2);
    });

    it('does not count unverified groups when the groups source has no data', () => {
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              currentGroupId: 'missing',
              currentGroupDisplayName: 'Grupo antiguo',
            }),
          ],
          groups: null,
        })
      );

      expect(result.rows[0]?.navigation.kind).toBe('unknown-group');
      expect(result.unverifiedGroupCount).toBe(0);
      expect(result.notices).toEqual([]);
    });
  });

  describe('absent machines', () => {
    it.each([
      { recent: 0, total: 25, absent: 0 },
      { recent: 12, total: 25, absent: 0 },
      { recent: 13, total: 25, absent: 0 },
      { recent: 18, total: 25, absent: 0 },
      { recent: 19, total: 25, absent: 6 },
      { recent: 23, total: 25, absent: 2 },
      { recent: 1, total: 2, absent: 0 },
      { recent: 2, total: 3, absent: 0 },
      { recent: 3, total: 4, absent: 1 },
    ])('$recent recent of $total yields $absent absent', ({ recent, total, absent }) => {
      const machines = Array.from({ length: total }, (_, index) =>
        machine(`PC${String(index + 1)}`, iso(index < recent ? NOW - HOUR : NOW - 10 * DAY))
      );

      const result = buildClassroomOverview(
        baseInput({
          classrooms: [classroom({ currentGroupId: 'g-on', machines, machineCount: total })],
          groups: ACTIVE_GROUPS,
        })
      );

      const absentNotice = result.notices.find((notice) => notice.kind === 'absent-machines');
      if (absent === 0) {
        expect(absentNotice).toBeUndefined();
      } else {
        expect(absentNotice).toEqual(
          expect.objectContaining({
            kind: 'absent-machines',
            classroomId: 'c1',
            classroomName: 'Aula 1',
            count: absent,
          })
        );
      }
    });

    it('treats exactly seven days as recent and one millisecond less as absent', () => {
      const machines = [
        machine('PC1', iso(NOW - HOUR)),
        machine('PC2', iso(NOW - HOUR)),
        machine('PC3', iso(NOW - HOUR)),
        machine('PC4', iso(NOW - 7 * DAY)),
      ];

      const exact = buildClassroomOverview(
        baseInput({
          classrooms: [classroom({ currentGroupId: 'g-on', machines, machineCount: 4 })],
          groups: ACTIVE_GROUPS,
        })
      );
      expect(exact.notices).toEqual([]);

      const old = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              currentGroupId: 'g-on',
              machines: machines.map((item, index) =>
                index === 3 ? machine('PC4', iso(NOW - 7 * DAY - 1)) : item
              ),
              machineCount: 4,
            }),
          ],
          groups: ACTIVE_GROUPS,
        })
      );
      expect(old.notices).toEqual([
        {
          kind: 'absent-machines',
          classroomId: 'c1',
          classroomName: 'Aula 1',
          count: 1,
          machineNames: ['PC4'],
        },
      ]);
    });

    it.each(['pending', 'started', 'failed'] as const)(
      'ignores machines being uninstalled (%s)',
      (state) => {
        const decommission = {
          state,
          requestedAt: iso(NOW - 10 * DAY),
          startedAt: null,
          attempt: null,
          failedAt: null,
          lastError: null,
        };
        const machines = [
          machine('PC1', iso(NOW - HOUR)),
          machine('PC2', iso(NOW - HOUR)),
          machine('PC3', iso(NOW - HOUR)),
          machine('PC4', iso(NOW - 10 * DAY)),
          machine('PC5', iso(NOW - 10 * DAY), decommission),
          machine('PC6', null),
          machine('PC7', 'not-a-date', decommission),
        ];

        const result = buildClassroomOverview(
          baseInput({
            classrooms: [
              classroom({
                currentGroupId: 'g-on',
                machines,
                machineCount: machines.length,
              }),
            ],
            groups: ACTIVE_GROUPS,
          })
        );

        expect(result.notices).toEqual([
          {
            kind: 'absent-machines',
            classroomId: 'c1',
            classroomName: 'Aula 1',
            count: 1,
            machineNames: ['PC4'],
          },
        ]);
      }
    );

    it('lists at most three names, oldest first and without the internal suffix', () => {
      const recent = Array.from({ length: 20 }, (_, index) =>
        machine(`PC${String(index + 1)}`, iso(NOW - HOUR))
      );
      const old = [8, 9, 10, 11, 12].map((days, index) =>
        machine(`OLD${String(index + 1)}--0123456789ab`, iso(NOW - days * DAY))
      );
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              currentGroupId: 'g-on',
              machines: [...recent, ...old],
              machineCount: 25,
            }),
          ],
          groups: ACTIVE_GROUPS,
        })
      );

      expect(result.notices).toEqual([
        {
          kind: 'absent-machines',
          classroomId: 'c1',
          classroomName: 'Aula 1',
          count: 5,
          machineNames: ['OLD5', 'OLD4', 'OLD3'],
        },
      ]);
    });

    it('takes the most recent lastSeen of every machine for the row', () => {
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              currentGroupId: 'g-on',
              machines: [
                machine('PC1', iso(NOW - 10 * DAY)),
                machine('PC2', iso(NOW - 2 * HOUR)),
                machine('PC3', null),
                machine('PC4', iso(NOW - 3 * HOUR), {
                  state: 'pending',
                  requestedAt: iso(NOW - DAY),
                  startedAt: null,
                  attempt: null,
                  failedAt: null,
                  lastError: null,
                }),
              ],
              machineCount: 4,
            }),
          ],
          groups: ACTIVE_GROUPS,
        })
      );

      expect(result.rows[0]?.lastSeen).toBe(NOW - 2 * HOUR);
    });

    it('leaves lastSeen null when no machine has a valid lastSeen', () => {
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              currentGroupId: 'g-on',
              machines: [machine('PC1', null), machine('PC2', 'not-a-date')],
              machineCount: 2,
            }),
          ],
          groups: ACTIVE_GROUPS,
        })
      );

      expect(result.rows[0]?.lastSeen).toBeNull();
    });
  });

  describe('requests', () => {
    it('groups pending app requests per classroom and counts orphans', () => {
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [classroom({ id: 'c1', name: 'Aula 1' })],
          appRequests: [{ classroomId: 'c1' }, { classroomId: 'c1' }, { classroomId: 'gone' }],
        })
      );

      expect(result.notices).toEqual([
        {
          kind: 'app-requests',
          classroomId: 'c1',
          classroomName: 'Aula 1',
          count: 2,
        },
      ]);
      expect(result.orphanAppRequestCount).toBe(1);
    });

    it('neither shows nor counts app requests without classroom data', () => {
      const result = buildClassroomOverview(
        baseInput({
          classrooms: null,
          appRequests: [{ classroomId: 'c1' }],
          pendingPageRequests: 3,
        })
      );

      expect(result.notices).toEqual([{ kind: 'page-requests', count: 3 }]);
      expect(result.orphanAppRequestCount).toBe(0);
    });

    it('adds one page requests notice when pending requests are positive', () => {
      const none = buildClassroomOverview(baseInput({ pendingPageRequests: 0 }));
      const some = buildClassroomOverview(baseInput({ pendingPageRequests: 4 }));

      expect(none.notices).toEqual([]);
      expect(some.notices).toEqual([{ kind: 'page-requests', count: 4 }]);
    });
  });

  describe('ordering and empty input', () => {
    it('sorts rows and notices numerically by name', () => {
      const oldMachines = (name: string): Machine[] => [
        machine('PC1', iso(NOW - HOUR)),
        machine('PC2', iso(NOW - HOUR)),
        machine('PC3', iso(NOW - HOUR)),
        machine(`${name}-old`, iso(NOW - 10 * DAY)),
      ];
      const result = buildClassroomOverview(
        baseInput({
          classrooms: [
            classroom({
              id: 'c10',
              name: 'Aula 10',
              displayName: 'Aula 10',
              currentGroupId: 'g-off',
              machineCount: 4,
              machines: oldMachines('a10'),
            }),
            classroom({
              id: 'c2',
              name: 'Aula 2',
              displayName: 'Aula 2',
              machineCount: 1,
            }),
            classroom({
              id: 'c3',
              name: 'Aula 3',
              displayName: 'Aula 3',
              currentGroupId: 'g-off',
              machineCount: 1,
            }),
            classroom({
              id: 'c1',
              name: 'Aula 1',
              displayName: 'Aula 1',
              currentGroupId: 'g-on',
              machineCount: 4,
              machines: oldMachines('a1'),
            }),
          ],
          groups: [
            { id: 'g-on', name: 'Activo' },
            { id: 'g-off', name: 'Apagado', enabled: false },
          ],
          pendingPageRequests: 1,
          appRequests: [{ classroomId: 'c2' }, { classroomId: 'c1' }],
        })
      );

      expect(result.rows.map((row) => row.name)).toEqual(['Aula 1', 'Aula 2', 'Aula 3', 'Aula 10']);
      expect(result.notices.map((notice) => notice.kind)).toEqual([
        'no-group',
        'disabled-group',
        'disabled-group',
        'absent-machines',
        'absent-machines',
        'app-requests',
        'app-requests',
        'page-requests',
      ]);
      expect(
        result.notices
          .filter((notice) => notice.kind === 'no-group' || notice.kind === 'disabled-group')
          .map((notice) => notice.classroomName)
      ).toEqual(['Aula 2', 'Aula 3', 'Aula 10']);
      expect(
        result.notices
          .filter((notice) => notice.kind === 'absent-machines')
          .map((notice) => notice.classroomName)
      ).toEqual(['Aula 1', 'Aula 10']);
      expect(
        result.notices
          .filter((notice) => notice.kind === 'app-requests')
          .map((notice) => notice.classroomName)
      ).toEqual(['Aula 1', 'Aula 2']);
    });

    it('returns nothing when every source is null', () => {
      const result = buildClassroomOverview({
        classrooms: null,
        groups: null,
        pendingPageRequests: null,
        appRequests: null,
        now: NOW,
        locale: 'es',
      });

      expect(result).toEqual({
        rows: [],
        notices: [],
        unverifiedGroupCount: 0,
        orphanAppRequestCount: 0,
        manualUnrestrictedCount: 0,
      });
    });
  });
});
