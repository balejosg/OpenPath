import { describe, expect, it } from 'vitest';
import {
  readClassroomListMetadata,
  toActiveClassroomRows,
  toClassroom,
  toClassroomFromModel,
  toClassroomListModel,
  toClassroomControlState,
  toClassroomControlStateFromModel,
  toClassrooms,
  type ClassroomListItem,
} from '../classrooms';

const baseItem = {
  createdAt: '2026-03-06T10:00:00.000Z',
  updatedAt: '2026-03-06T10:00:00.000Z',
  exclusiveAccess: false,
  exclusiveTeacherId: null,
} satisfies Pick<
  ClassroomListItem,
  'createdAt' | 'updatedAt' | 'exclusiveAccess' | 'exclusiveTeacherId'
>;

type CompatibleClassroomListItem = ClassroomListItem & {
  defaultGroupDisplayName?: string | null;
  currentGroupDisplayName?: string | null;
};

describe('classrooms adapter', () => {
  it('maps classrooms list items with readable metadata into the shared Classroom shape', () => {
    const listItem: CompatibleClassroomListItem = {
      ...baseItem,
      id: 'classroom-1',
      name: 'Lab Norte',
      displayName: 'Lab Norte',
      defaultGroupId: 'group-1',
      defaultGroupDisplayName: 'Plan Norte',
      machineCount: 12,
      activeGroupId: 'group-2',
      activeGroupUnrestricted: false,
      currentGroupId: 'group-2',
      currentGroupDisplayName: 'Plan Manual',
      currentGroupSource: 'manual',
      status: 'operational',
      onlineMachineCount: 10,
      captivePortalDomains: ['login.example.test'],
      machines: [],
    };

    expect(readClassroomListMetadata(listItem)).toEqual({
      defaultGroupDisplayName: 'Plan Norte',
      currentGroupDisplayName: 'Plan Manual',
    });

    const classroom = toClassroom(listItem);

    expect(classroom).toEqual({
      id: 'classroom-1',
      name: 'Lab Norte',
      displayName: 'Lab Norte',
      defaultGroupId: 'group-1',
      defaultGroupDisplayName: 'Plan Norte',
      computerCount: 12,
      activeGroup: 'group-2',
      activeGroupUnrestricted: false,
      currentGroupId: 'group-2',
      currentGroupDisplayName: 'Plan Manual',
      currentGroupSource: 'manual',
      status: 'operational',
      onlineMachineCount: 10,
      captivePortalDomains: ['login.example.test'],
      exclusiveAccess: false,
      exclusiveTeacherId: null,
      machines: [],
    });

    const model = toClassroomListModel(listItem);
    expect(toClassroomFromModel(model)).toEqual(classroom);
  });

  it('normalizes missing readable metadata to null without a cast', () => {
    const classroom = toClassroom({
      ...baseItem,
      id: 'classroom-2',
      name: 'Lab Sur',
      displayName: 'Lab Sur',
      defaultGroupId: null,
      machineCount: 0,
      activeGroupId: null,
      activeGroupUnrestricted: false,
      currentGroupId: null,
      currentGroupSource: 'none',
      status: 'operational',
      onlineMachineCount: 0,
      captivePortalDomains: [],
      machines: [],
    });

    expect(classroom.defaultGroupDisplayName).toBeNull();
    expect(classroom.currentGroupDisplayName).toBeNull();
  });

  it('maps control-state consumers to the same metadata source', () => {
    const listItem: CompatibleClassroomListItem = {
      ...baseItem,
      id: 'classroom-3',
      name: 'Aula 3',
      displayName: 'Aula 3',
      defaultGroupId: 'group-1',
      currentGroupId: 'group-1',
      currentGroupSource: 'default',
      activeGroupId: null,
      activeGroupUnrestricted: false,
      defaultGroupDisplayName: 'Plan Aula 3',
      currentGroupDisplayName: 'Plan Aula 3',
      machineCount: 8,
      status: 'operational',
      onlineMachineCount: 8,
      captivePortalDomains: ['wifi.example.test'],
      machines: [],
    };

    const controlState = toClassroomControlState(listItem);
    const model = toClassroomListModel(listItem);

    expect(toClassrooms([listItem])).toHaveLength(1);
    expect(controlState).toEqual({
      id: 'classroom-3',
      name: 'Aula 3',
      displayName: 'Aula 3',
      defaultGroupId: 'group-1',
      defaultGroupDisplayName: 'Plan Aula 3',
      activeGroupId: null,
      activeGroupUnrestricted: false,
      currentGroupId: 'group-1',
      currentGroupDisplayName: 'Plan Aula 3',
      currentGroupSource: 'default',
    });
    expect(toClassroomControlStateFromModel(model)).toEqual(controlState);
  });

  it('derives active classroom rows from the shared control-state selector', () => {
    const controlStates = [
      {
        id: 'classroom-4',
        name: 'Lab Manual',
        displayName: 'Laboratorio Manual',
        defaultGroupId: 'group-default',
        defaultGroupDisplayName: 'Grupo Base',
        activeGroupId: 'group-manual',
        currentGroupId: 'group-manual',
        currentGroupDisplayName: 'Grupo Manual',
        currentGroupSource: null,
      },
    ];

    const groupById = new Map([
      [
        'group-manual',
        {
          id: 'group-manual',
          name: 'grupo-manual',
          displayName: 'Grupo Manual',
          enabled: true,
        },
      ],
    ]);

    expect(toActiveClassroomRows(controlStates, groupById)).toEqual([
      {
        classroomId: 'classroom-4',
        classroomName: 'Laboratorio Manual',
        groupId: 'group-manual',
        group: {
          id: 'group-manual',
          name: 'grupo-manual',
          displayName: 'Grupo Manual',
          enabled: true,
        },
        source: 'manual',
        hasManualOverride: true,
        unrestricted: false,
      },
    ]);
  });

  it('carries exclusive access and treats an API without it as shared', () => {
    const item: CompatibleClassroomListItem = {
      ...baseItem,
      id: 'classroom-x',
      name: 'Aula X',
      displayName: 'Aula X',
      defaultGroupId: null,
      machineCount: 0,
      activeGroupId: null,
      activeGroupUnrestricted: false,
      currentGroupId: null,
      currentGroupSource: 'none',
      status: 'operational',
      onlineMachineCount: 0,
      captivePortalDomains: [],
      machines: [],
    };

    expect(
      toClassroom({ ...item, exclusiveAccess: true, exclusiveTeacherId: 'teacher-1' })
    ).toMatchObject({ exclusiveAccess: true, exclusiveTeacherId: 'teacher-1' });

    const older: Record<string, unknown> = { ...item };
    delete older.exclusiveAccess;
    delete older.exclusiveTeacherId;
    expect(toClassroom(older as ClassroomListItem)).toMatchObject({
      exclusiveAccess: false,
      exclusiveTeacherId: null,
    });
  });

  it('includes free browsing manual overrides as active classrooms', () => {
    const rows = toActiveClassroomRows(
      [
        {
          id: 'classroom-free',
          name: 'Aula Libre',
          displayName: 'Aula Libre',
          defaultGroupId: 'group-default',
          defaultGroupDisplayName: 'Grupo Default',
          activeGroupId: null,
          activeGroupUnrestricted: true,
          currentGroupId: null,
          currentGroupDisplayName: null,
          currentGroupSource: 'manual',
        },
      ],
      new Map()
    );

    expect(rows).toEqual([
      {
        classroomId: 'classroom-free',
        classroomName: 'Aula Libre',
        groupId: '',
        group: null,
        source: 'manual',
        hasManualOverride: true,
        unrestricted: true,
      },
    ]);
  });

  it('copies currentClass and machine health only when the API sends them', () => {
    const health = {
      status: 'DEGRADED',
      reasonCodes: ['watchdog_stale'],
      firewallActive: true,
      dnsResolving: null,
      reportedAt: '2026-12-29T10:00:00.000Z',
    };
    const currentClass = { teacherName: 'Ana', endsAt: '2026-12-29T11:25:00.000Z' };
    const item: CompatibleClassroomListItem = {
      ...baseItem,
      id: 'classroom-fields',
      name: 'Aula Campos',
      displayName: 'Aula Campos',
      defaultGroupId: null,
      machineCount: 1,
      activeGroupId: null,
      activeGroupUnrestricted: false,
      currentGroupId: null,
      currentGroupSource: 'none',
      status: 'operational',
      onlineMachineCount: 1,
      captivePortalDomains: [],
      currentClass,
      machines: [
        {
          id: 'm1',
          hostname: 'pc-01',
          lastSeen: '2026-12-29T10:00:00.000Z',
          status: 'online',
          configPosture: null,
          firefoxRegistration: null,
          decommission: null,
          health,
        },
      ],
    } as CompatibleClassroomListItem;

    const model = toClassroomListModel(item);
    const classroom = toClassroomFromModel(model);
    expect(model.currentClass).toEqual(currentClass);
    expect(model.machines?.[0]?.health).toEqual(health);
    expect(classroom.currentClass).toEqual(currentClass);
    expect(classroom.machines?.[0]?.health).toEqual(health);
    expect(toClassroom(item).currentClass).toEqual(currentClass);
    expect(toClassroom(item).machines?.[0]?.health).toEqual(health);

    const withoutFields: CompatibleClassroomListItem = {
      ...baseItem,
      id: 'classroom-old',
      name: 'Aula Antigua',
      displayName: 'Aula Antigua',
      defaultGroupId: null,
      machineCount: 1,
      activeGroupId: null,
      activeGroupUnrestricted: false,
      currentGroupId: null,
      currentGroupSource: 'none',
      status: 'operational',
      onlineMachineCount: 1,
      captivePortalDomains: [],
      machines: [
        {
          id: 'm1',
          hostname: 'pc-01',
          lastSeen: '2026-12-29T10:00:00.000Z',
          status: 'online',
          configPosture: null,
          firefoxRegistration: null,
          decommission: null,
        },
      ],
    };
    const oldModel = toClassroomListModel(withoutFields);
    const oldClassroom = toClassroom(withoutFields);
    expect('currentClass' in oldModel).toBe(false);
    expect('health' in (oldModel.machines?.[0] ?? {})).toBe(false);
    expect('currentClass' in oldClassroom).toBe(false);
    expect('health' in (oldClassroom.machines?.[0] ?? {})).toBe(false);

    const explicitNull = toClassroomListModel({
      ...withoutFields,
      currentClass: null,
      machines: [{ ...withoutFields.machines[0], health: null }],
    } as CompatibleClassroomListItem);
    expect('currentClass' in explicitNull).toBe(true);
    expect(explicitNull.currentClass).toBeNull();
    expect('health' in (explicitNull.machines?.[0] ?? {})).toBe(true);
    expect(explicitNull.machines?.[0]?.health).toBeNull();
  });
});
