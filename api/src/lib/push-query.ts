/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 */

import { eq, sql } from 'drizzle-orm';
import { db } from '../db/index.js';
import { pushSubscriptions, whitelistGroups } from '../db/schema.js';
import { dbRowToRecord, VAPID_CONFIGURED } from './push-shared.js';
import type { SubscriptionRecord } from './push-shared.js';
import { config } from '../config.js';

export interface GroupSubscriptionContext {
  id: string;
  name: string;
  displayName: string;
  ownerUserId: string | null;
}

export async function getGroupSubscriptionContext(
  groupId: string
): Promise<GroupSubscriptionContext | null> {
  const [group] = await db
    .select({
      id: whitelistGroups.id,
      name: whitelistGroups.name,
      displayName: whitelistGroups.displayName,
      ownerUserId: whitelistGroups.ownerUserId,
    })
    .from(whitelistGroups)
    .where(eq(whitelistGroups.id, groupId))
    .limit(1);

  return group ?? null;
}

export async function getSubscriptionsForGroup(groupId: string): Promise<SubscriptionRecord[]> {
  const group = await getGroupSubscriptionContext(groupId);
  const ownerUserId = group?.ownerUserId ?? null;

  const rows = await db
    .select()
    .from(pushSubscriptions)
    .where(
      ownerUserId
        ? sql`(${pushSubscriptions.groupIds} @> ARRAY[${groupId}]::text[] OR ${pushSubscriptions.groupIds} @> ARRAY['*']::text[] OR (${pushSubscriptions.scope} = 'own' AND ${pushSubscriptions.userId} = ${ownerUserId}))`
        : sql`(${pushSubscriptions.groupIds} @> ARRAY[${groupId}]::text[] OR ${pushSubscriptions.groupIds} @> ARRAY['*']::text[])`
    );

  const seenEndpoints = new Set<string>();
  const seenIds = new Set<string>();
  const records: SubscriptionRecord[] = [];
  for (const row of rows) {
    if (seenEndpoints.has(row.endpoint) || seenIds.has(row.id)) continue;
    seenEndpoints.add(row.endpoint);
    seenIds.add(row.id);
    records.push(dbRowToRecord(row));
  }

  return records;
}

export async function getSubscriptionsForUser(userId: string): Promise<SubscriptionRecord[]> {
  const rows = await db
    .select()
    .from(pushSubscriptions)
    .where(eq(pushSubscriptions.userId, userId));

  return rows.map(dbRowToRecord);
}

export function getVapidPublicKey(): string | null {
  return config.vapidPublicKey || null;
}

export function isPushEnabled(): boolean {
  return VAPID_CONFIGURED;
}
