import assert from 'node:assert/strict';
import { test } from 'node:test';
import { getTableName } from 'drizzle-orm';

import * as schema from '../src/schema.js';

void test('schema exports the canonical OpenPath tables', () => {
  const tables = [
    schema.users,
    schema.roles,
    schema.roleGroups,
    schema.requests,
    schema.classrooms,
    schema.machines,
    schema.schedules,
    schema.machineExemptions,
    schema.classroomAppRequests,
    schema.classroomApprovedApps,
    schema.tokens,
    schema.settings,
    schema.pushSubscriptions,
    schema.healthReports,
    schema.agentReleases,
    schema.whitelistGroups,
    schema.whitelistRules,
    schema.apiTokens,
    schema.dashboardUsers,
  ];

  assert.deepEqual(
    tables.map((table) => getTableName(table)),
    [
      'users',
      'roles',
      'role_groups',
      'requests',
      'classrooms',
      'machines',
      'schedules',
      'machine_exemptions',
      'classroom_app_requests',
      'classroom_approved_apps',
      'tokens',
      'settings',
      'push_subscriptions',
      'health_reports',
      'agent_releases',
      'whitelist_groups',
      'whitelist_rules',
      'api_tokens',
      'dashboard_users',
    ]
  );
});

void test('machineExemptions keeps the canonical column and constraint surface', () => {
  const columns = Object.keys(schema.machineExemptions).filter((key) => key !== 'enableRLS');
  assert.deepEqual(columns, [
    'id',
    'machineId',
    'classroomId',
    'scheduleId',
    'groupId',
    'source',
    'reason',
    'createdBy',
    'createdAt',
    'expiresAt',
  ]);

  const inferred: schema.MachineExemption = {
    id: 'exempt_1',
    machineId: 'machine-1',
    classroomId: 'classroom-1',
    scheduleId: null,
    groupId: null,
    source: 'operational',
    reason: 'Maintenance',
    createdBy: null,
    createdAt: null,
    expiresAt: new Date(),
  };
  assert.equal(inferred.machineId, 'machine-1');
});
