import { describe, test } from 'node:test';

import assert from 'node:assert/strict';
import { eq, inArray } from 'drizzle-orm';
import webPush from 'web-push';

import type { DomainRequest } from '../src/types/index.js';
import type { SubscriptionRecord } from '../src/lib/push-shared.js';
import {
  createMockSubscription,
  getPushScenario,
  parseTRPC,
  registerPushLifecycle,
  trpcMutate,
  trpcQuery,
} from './push-test-harness.js';

interface CreateGroupResult {
  id?: string;
}

interface PushStatusResult {
  subscriptions?: { id?: string; scope?: string; groupIds?: string[] }[];
}

interface PushSubscribeResult {
  subscriptionId?: string;
  groupIds?: string[];
}

interface CapturedPayload {
  title: string;
  body: string;
  data: {
    groupName?: string;
    isOwnGroup?: boolean;
  };
}

registerPushLifecycle();

async function createGroupAsAdmin(name: string): Promise<string> {
  const response = await trpcMutate(
    'groups.create',
    { name, displayName: name },
    { Authorization: `Bearer ${getPushScenario().adminToken}` }
  );
  assert.equal(response.status, 200);
  const data = (await parseTRPC(response)).data as CreateGroupResult;
  assert.ok(data.id);
  return data.id;
}

async function getGroupSubscriptions(groupId: string): Promise<SubscriptionRecord[]> {
  const { getSubscriptionsForGroup } = await import('../src/lib/push.js');
  return await getSubscriptionsForGroup(groupId);
}

void describe('Push Notifications API - ownership scopes', { timeout: 45_000 }, () => {
  void test('own-scope subscriptions follow group authorship dynamically', async () => {
    const { db } = await import('../src/db/index.js');
    const { pushSubscriptions, whitelistGroups } = await import('../src/db/schema.js');
    const { saveSubscription } = await import('../src/lib/push.js');
    const scenario = getPushScenario();
    const suffix = `${String(Date.now())}-${Math.random().toString(36).slice(2, 6)}`;
    const groupId = await createGroupAsAdmin(`push-own-${suffix}`);
    const secondGroupId = await createGroupAsAdmin(`push-own-2-${suffix}`);
    const ownerlessGroupId = `push-ownerless-${suffix}`;

    await db.insert(whitelistGroups).values({
      id: ownerlessGroupId,
      name: ownerlessGroupId,
      displayName: 'Ownerless push group',
    });

    const adminOwn = createMockSubscription('own-admin');
    const teacherOwn = createMockSubscription('own-teacher');
    const wildcard = createMockSubscription('wildcard-teacher');
    const explicit = createMockSubscription('explicit-teacher');
    const endpoints = [
      adminOwn.endpoint,
      teacherOwn.endpoint,
      wildcard.endpoint,
      explicit.endpoint,
    ];

    try {
      await saveSubscription(scenario.adminUserId, [], adminOwn, 'test', 'own');
      await saveSubscription(scenario.teacherUserId, [], teacherOwn, 'test', 'own');
      await saveSubscription(scenario.teacherUserId, ['*'], wildcard, 'test', 'groups');
      await saveSubscription(scenario.teacherUserId, [groupId], explicit, 'test', 'groups');

      const subscriptions = await getGroupSubscriptions(groupId);
      const selectedEndpoints = subscriptions.map((sub) => sub.subscription.endpoint);

      assert.ok(selectedEndpoints.includes(adminOwn.endpoint));
      assert.ok(selectedEndpoints.includes(wildcard.endpoint));
      assert.ok(selectedEndpoints.includes(explicit.endpoint));
      assert.equal(selectedEndpoints.includes(teacherOwn.endpoint), false);
      assert.equal(new Set(selectedEndpoints).size, selectedEndpoints.length);
      assert.equal(new Set(subscriptions.map((sub) => sub.id)).size, subscriptions.length);

      const dynamicSubscriptions = await getGroupSubscriptions(secondGroupId);
      const dynamicEndpoints = dynamicSubscriptions.map((sub) => sub.subscription.endpoint);
      assert.ok(dynamicEndpoints.includes(adminOwn.endpoint));
      assert.equal(dynamicEndpoints.includes(explicit.endpoint), false);

      const ownerlessSubscriptions = await getGroupSubscriptions(ownerlessGroupId);
      const ownerlessEndpoints = ownerlessSubscriptions.map((sub) => sub.subscription.endpoint);
      assert.equal(ownerlessEndpoints.includes(adminOwn.endpoint), false);
      assert.equal(ownerlessEndpoints.includes(teacherOwn.endpoint), false);
      assert.ok(ownerlessEndpoints.includes(wildcard.endpoint));
    } finally {
      await db.delete(pushSubscriptions).where(inArray(pushSubscriptions.endpoint, endpoints));
      await db
        .delete(whitelistGroups)
        .where(inArray(whitelistGroups.id, [groupId, secondGroupId, ownerlessGroupId]));
    }
  });

  void test('push.getStatus exposes scope and presents wildcard legacy rows as all', async () => {
    const { db } = await import('../src/db/index.js');
    const { pushSubscriptions } = await import('../src/db/schema.js');
    const { saveSubscription } = await import('../src/lib/push.js');
    const scenario = getPushScenario();

    const adminDefault = createMockSubscription('status-admin-default');
    const teacherExplicit = createMockSubscription('status-teacher-explicit');
    const adminOwn = createMockSubscription('status-admin-own');
    const endpoints = [adminDefault.endpoint, teacherExplicit.endpoint, adminOwn.endpoint];

    try {
      const adminSubscribe = await trpcMutate(
        'push.subscribe',
        { subscription: adminDefault },
        { Authorization: `Bearer ${scenario.adminToken}` }
      );
      assert.equal(adminSubscribe.status, 200);
      const adminSubscribeData = (await parseTRPC(adminSubscribe)).data as PushSubscribeResult;
      assert.ok(adminSubscribeData.groupIds?.includes('*'));

      const teacherSubscribe = await trpcMutate(
        'push.subscribe',
        { subscription: teacherExplicit, groupIds: ['ciencias-3eso'] },
        { Authorization: `Bearer ${scenario.teacherToken}` }
      );
      assert.equal(teacherSubscribe.status, 200);
      const teacherSubscribeData = (await parseTRPC(teacherSubscribe)).data as PushSubscribeResult;

      const ownRecord = await saveSubscription(scenario.adminUserId, [], adminOwn, 'test', 'own');

      const adminStatus = await trpcQuery('push.getStatus', undefined, {
        Authorization: `Bearer ${scenario.adminToken}`,
      });
      assert.equal(adminStatus.status, 200);
      const adminStatusData = (await parseTRPC(adminStatus)).data as PushStatusResult;
      const wildcardRow = adminStatusData.subscriptions?.find(
        (sub) => sub.id === adminSubscribeData.subscriptionId
      );
      assert.equal(wildcardRow?.scope, 'all');
      const ownRow = adminStatusData.subscriptions?.find((sub) => sub.id === ownRecord.id);
      assert.equal(ownRow?.scope, 'own');

      const teacherStatus = await trpcQuery('push.getStatus', undefined, {
        Authorization: `Bearer ${scenario.teacherToken}`,
      });
      assert.equal(teacherStatus.status, 200);
      const teacherStatusData = (await parseTRPC(teacherStatus)).data as PushStatusResult;
      const explicitRow = teacherStatusData.subscriptions?.find(
        (sub) => sub.id === teacherSubscribeData.subscriptionId
      );
      assert.equal(explicitRow?.scope, 'groups');
    } finally {
      await db.delete(pushSubscriptions).where(inArray(pushSubscriptions.endpoint, endpoints));
    }
  });

  void test('notifications carry the group name and distinguish own from foreign groups', async () => {
    const { db } = await import('../src/db/index.js');
    const { classrooms, machines, pushSubscriptions, whitelistGroups } =
      await import('../src/db/schema.js');
    const { saveSubscription, notifyTeachersOfNewRequest } = await import('../src/lib/push.js');
    const scenario = getPushScenario();
    const suffix = `${String(Date.now())}-${Math.random().toString(36).slice(2, 6)}`;
    const groupName = `push-notify-${suffix}`;
    const classroomId = `push-room-${suffix}`;
    const groupId = await createGroupAsAdmin(groupName);

    const adminOwn = createMockSubscription('notify-admin-own');
    const teacherAll = createMockSubscription('notify-teacher-all');
    const endpoints = [adminOwn.endpoint, teacherAll.endpoint];
    const captured = new Map<string, CapturedPayload>();
    const originalSendNotification = webPush.sendNotification;
    const sendStub = (
      subscription: { endpoint?: string },
      payload: string | Buffer
    ): Promise<{ statusCode: number; body: string; headers: Record<string, string> }> => {
      const parsed = JSON.parse(
        typeof payload === 'string' ? payload : payload.toString('utf8')
      ) as CapturedPayload;
      if (subscription.endpoint) captured.set(subscription.endpoint, parsed);
      return Promise.resolve({ statusCode: 201, body: '', headers: {} });
    };

    try {
      await saveSubscription(scenario.adminUserId, [], adminOwn, 'test', 'own');
      await saveSubscription(scenario.teacherUserId, [groupId], teacherAll, 'test', 'all');

      (webPush as unknown as { sendNotification: typeof sendStub }).sendNotification = sendStub;

      const request = {
        id: `req-${suffix}`,
        domain: 'nuevo-dominio.example.com',
        reason: '',
        requesterEmail: '',
        groupId,
        status: 'pending',
        createdAt: new Date().toISOString(),
        updatedAt: new Date().toISOString(),
        resolvedAt: null,
        resolvedBy: null,
      } satisfies DomainRequest;

      const result = await notifyTeachersOfNewRequest(request);
      assert.equal(result.sent, 2);

      const ownPayload = captured.get(adminOwn.endpoint);
      const otherPayload = captured.get(teacherAll.endpoint);
      assert.ok(ownPayload);
      assert.ok(otherPayload);
      assert.match(ownPayload.title, /your group/i);
      assert.match(ownPayload.body, new RegExp(groupName));
      assert.equal(ownPayload.data.groupName, groupName);
      assert.equal(ownPayload.data.isOwnGroup, true);
      assert.match(otherPayload.title, /another group/i);
      assert.match(otherPayload.body, new RegExp(groupName));
      assert.equal(otherPayload.data.groupName, groupName);
      assert.equal(otherPayload.data.isOwnGroup, false);

      // The classroom is now exclusive and has no teacher: administrators only.
      await db.insert(classrooms).values({
        id: classroomId,
        name: classroomId,
        displayName: 'Exclusive push classroom',
        exclusiveAccess: true,
      });
      await db.insert(machines).values({ id: classroomId, hostname: classroomId, classroomId });
      captured.clear();
      await notifyTeachersOfNewRequest({ ...request, machineHostname: classroomId });
      assert.deepEqual([...captured.keys()], [adminOwn.endpoint]);

      await db
        .update(classrooms)
        .set({ exclusiveTeacherId: scenario.teacherUserId })
        .where(eq(classrooms.id, classroomId));
      captured.clear();
      await notifyTeachersOfNewRequest({ ...request, machineHostname: classroomId });
      assert.deepEqual([...captured.keys()].sort(), [...endpoints].sort());
    } finally {
      (
        webPush as unknown as { sendNotification: typeof originalSendNotification }
      ).sendNotification = originalSendNotification;
      await db.delete(pushSubscriptions).where(inArray(pushSubscriptions.endpoint, endpoints));
      await db.delete(classrooms).where(eq(classrooms.id, classroomId));
      await db.delete(whitelistGroups).where(eq(whitelistGroups.id, groupId));
    }
  });
});
