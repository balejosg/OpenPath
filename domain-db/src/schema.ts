/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 *
 * Drizzle ORM Schema Definition
 * This is the source of truth for database types and migrations.
 */

import {
  pgTable,
  varchar,
  text,
  timestamp,
  integer,
  time,
  uuid,
  bigint,
  unique,
  uniqueIndex,
  index,
  check,
  boolean,
  jsonb,
  customType,
  primaryKey,
} from 'drizzle-orm/pg-core';
import { sql } from 'drizzle-orm';

const bytea = customType<{ data: Buffer; driverData: Buffer }>({
  dataType() {
    return 'bytea';
  },
});

// =============================================================================
// Users Table
// =============================================================================

export const users = pgTable('users', {
  id: varchar('id', { length: 50 }).primaryKey(),
  email: varchar('email', { length: 255 }).unique().notNull(),
  name: varchar('name', { length: 255 }).notNull(),
  passwordHash: varchar('password_hash', { length: 255 }),
  googleId: varchar('google_id', { length: 255 }).unique(),
  isActive: boolean('is_active').default(true).notNull(),
  emailVerified: boolean('email_verified').default(false).notNull(),
  createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
  updatedAt: timestamp('updated_at', { withTimezone: true }).defaultNow(),
});

// =============================================================================
// Roles Table
// =============================================================================

export const roles = pgTable(
  'roles',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    userId: varchar('user_id', { length: 50 })
      .notNull()
      .references(() => users.id, { onDelete: 'cascade' }),
    role: varchar('role', { length: 20 }).notNull(), // 'admin' | 'teacher' | 'student'
    // Deferred normalization: IDs are validated on write until these arrays are replaced by join tables.
    groupIds: text('group_ids').array(),
    createdBy: varchar('created_by', { length: 50 }).references(() => users.id),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
    updatedAt: timestamp('updated_at', { withTimezone: true }).defaultNow(),
    expiresAt: timestamp('expires_at', { withTimezone: true }),
  },
  (table) => [
    unique('roles_user_id_key').on(table.userId),
    index('roles_role_idx').on(table.role),
    index('roles_group_ids_gin_idx').using('gin', table.groupIds),
  ]
);

// =============================================================================
// Role Groups Join Table
// =============================================================================

export const roleGroups = pgTable(
  'role_groups',
  {
    roleId: varchar('role_id', { length: 50 })
      .notNull()
      .references(() => roles.id, { onDelete: 'cascade' }),
    groupId: varchar('group_id', { length: 50 })
      .notNull()
      .references(() => whitelistGroups.id, { onDelete: 'cascade' }),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow().notNull(),
  },
  (table) => [
    primaryKey({ columns: [table.roleId, table.groupId] }),
    index('role_groups_role_id_idx').on(table.roleId),
    index('role_groups_group_id_idx').on(table.groupId),
  ]
);

// =============================================================================
// Requests Table
// =============================================================================

export const requests = pgTable(
  'requests',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    domain: varchar('domain', { length: 255 }).notNull(),
    reason: text('reason'),
    requesterEmail: varchar('requester_email', { length: 255 }),
    groupId: varchar('group_id', { length: 50 })
      .notNull()
      .references(() => whitelistGroups.id, { onDelete: 'cascade' }),
    source: varchar('source', { length: 50 }).default('unknown'),
    machineHostname: varchar('machine_hostname', { length: 255 }),
    originHost: varchar('origin_host', { length: 255 }),
    originPage: text('origin_page'),
    clientVersion: varchar('client_version', { length: 50 }),
    errorType: varchar('error_type', { length: 100 }),
    status: varchar('status', { length: 20 }).default('pending'),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
    updatedAt: timestamp('updated_at', { withTimezone: true }).defaultNow(),
    resolvedAt: timestamp('resolved_at', { withTimezone: true }),
    resolvedBy: varchar('resolved_by', { length: 255 }),
    resolutionNote: text('resolution_note'),
  },
  (table) => [
    index('requests_group_created_idx').on(table.groupId, table.createdAt),
    index('requests_status_created_idx').on(table.status, table.createdAt),
  ]
);

// =============================================================================
// Classrooms Table
// =============================================================================

export const classrooms = pgTable(
  'classrooms',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    name: varchar('name', { length: 100 }).unique().notNull(),
    displayName: varchar('display_name', { length: 255 }).notNull(),
    defaultGroupId: varchar('default_group_id', { length: 50 }).references(
      () => whitelistGroups.id,
      {
        onDelete: 'set null',
      }
    ),
    activeGroupId: varchar('active_group_id', { length: 50 }).references(() => whitelistGroups.id, {
      onDelete: 'set null',
    }),
    activeUnrestricted: boolean('active_unrestricted').default(false).notNull(),
    captivePortalDomains: text('captive_portal_domains')
      .array()
      .default(sql`'{}'::text[]`)
      .notNull(),
    // Internet and USB of virtual machines: habitual value plus an optional
    // temporary permission, optionally bound to the group that had the class.
    vmInternetBlocked: boolean('vm_internet_blocked').default(true).notNull(),
    vmInternetAllowedUntil: timestamp('vm_internet_allowed_until', { withTimezone: true }),
    vmInternetBoundGroupId: varchar('vm_internet_bound_group_id', { length: 50 }),
    vmInternetBoundGroupSource: varchar('vm_internet_bound_group_source', { length: 16 }),
    // Exclusive access: only administrators and this teacher reach the classroom.
    // The flag is separate from the teacher so that deleting the user leaves the
    // classroom closed (administrators only) instead of open to every teacher.
    exclusiveAccess: boolean('exclusive_access').default(false).notNull(),
    exclusiveTeacherId: varchar('exclusive_teacher_id', { length: 50 }).references(() => users.id, {
      onDelete: 'set null',
    }),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
    updatedAt: timestamp('updated_at', { withTimezone: true }).defaultNow(),
  },
  (table) => [
    check(
      'classrooms_active_unrestricted_check',
      sql`NOT ${table.activeUnrestricted} OR ${table.activeGroupId} IS NULL`
    ),
    check(
      'classrooms_exclusive_teacher_check',
      sql`${table.exclusiveAccess} OR ${table.exclusiveTeacherId} IS NULL`
    ),
  ]
);

// =============================================================================
// Machines Table
// =============================================================================

export const machines = pgTable(
  'machines',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    hostname: varchar('hostname', { length: 255 }).unique().notNull(),
    reportedHostname: varchar('reported_hostname', { length: 255 }),
    classroomId: varchar('classroom_id', { length: 50 }).references(() => classrooms.id, {
      onDelete: 'cascade',
    }),
    version: varchar('version', { length: 50 }).default('unknown'),
    // Latest effective flag/config posture reported by the agent's health
    // payload; null = agent has not reported it. Flat allowlisted key→value
    // string map; shape matches ConfigPosture in @openpath/shared (kept as a
    // plain string record here so the DB schema stays import-free of
    // workspace packages).
    configPosture: jsonb('config_posture').$type<Record<string, string>>(),
    // Latest Firefox managed-extension registration state reported by the
    // agent's health payload; null = agent has not reported it. Shape matches
    // FirefoxRegistrationHealth in @openpath/shared (mirrored inline to keep
    // the DB schema import-free of workspace packages).
    firefoxRegistration: jsonb('firefox_registration').$type<{
      registered: number;
      targetCount: number;
      lastCheckedAt?: string;
    }>(),
    lastSeen: timestamp('last_seen', { withTimezone: true }).defaultNow(),
    downloadTokenHash: varchar('download_token_hash', { length: 64 }).unique(),
    downloadTokenLastRotatedAt: timestamp('download_token_last_rotated_at', { withTimezone: true }),
    // Canary ring assignment is server-side: the agent never chooses it.
    agentRing: varchar('agent_ring', { length: 20 }).default('stable').notNull(),
    // Remote decommission request (server-issued command; see shared machine-decommission).
    decommissionCommandId: varchar('decommission_command_id', { length: 64 }),
    decommissionRequestedAt: timestamp('decommission_requested_at', { withTimezone: true }),
    decommissionRequestedBy: varchar('decommission_requested_by', { length: 50 }),
    decommissionStartedAt: timestamp('decommission_started_at', { withTimezone: true }),
    decommissionAttempt: integer('decommission_attempt'),
    decommissionFailedAt: timestamp('decommission_failed_at', { withTimezone: true }),
    decommissionLastError: varchar('decommission_last_error', { length: 500 }),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
    updatedAt: timestamp('updated_at', { withTimezone: true }).defaultNow(),
  },
  (table) => [
    index('machines_classroom_created_idx').on(table.classroomId, table.createdAt),
    uniqueIndex('machines_decommission_command_id_idx')
      .on(table.decommissionCommandId)
      .where(sql`${table.decommissionCommandId} IS NOT NULL`),
    check('machines_agent_ring_check', sql`${table.agentRing} IN ('stable', 'canary')`),
  ]
);

/** Token hashes of machines an administrator removed: their agents still fail open. */
export const removedMachineTokens = pgTable('removed_machine_tokens', {
  tokenHash: varchar('token_hash', { length: 64 }).primaryKey(),
  removedAt: timestamp('removed_at', { withTimezone: true }).defaultNow().notNull(),
});

// =============================================================================
// Schedules Table
// =============================================================================

export const schedules = pgTable(
  'schedules',
  {
    id: uuid('id').primaryKey().defaultRandom(),
    classroomId: varchar('classroom_id', { length: 50 })
      .notNull()
      .references(() => classrooms.id, { onDelete: 'cascade' }),
    teacherId: varchar('teacher_id', { length: 50 })
      .notNull()
      .references(() => users.id),
    groupId: varchar('group_id', { length: 50 })
      .notNull()
      .references(() => whitelistGroups.id, { onDelete: 'cascade' }),

    // Weekly scheduling (Mon-Fri). Null for one-off schedules.
    dayOfWeek: integer('day_of_week'),
    startTime: time('start_time'),
    endTime: time('end_time'),

    // One-off scheduling (absolute instants). Null for weekly schedules.
    startAt: timestamp('start_at', { withTimezone: true }),
    endAt: timestamp('end_at', { withTimezone: true }),

    recurrence: varchar('recurrence', { length: 20 }).default('weekly'),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
    updatedAt: timestamp('updated_at', { withTimezone: true }).defaultNow(),
  },
  (table) => [
    index('schedules_classroom_weekly_idx').on(table.classroomId, table.dayOfWeek, table.startTime),
    index('schedules_classroom_one_off_start_idx').on(table.classroomId, table.startAt),
  ]
);

// =============================================================================
// Machine Exemptions Table
// =============================================================================

export const machineExemptions = pgTable(
  'machine_exemptions',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    machineId: varchar('machine_id', { length: 50 })
      .notNull()
      .references(() => machines.id, { onDelete: 'cascade' }),
    classroomId: varchar('classroom_id', { length: 50 })
      .notNull()
      .references(() => classrooms.id, { onDelete: 'cascade' }),
    scheduleId: uuid('schedule_id').references(() => schedules.id, { onDelete: 'cascade' }),
    groupId: varchar('group_id', { length: 50 }).references(() => whitelistGroups.id, {
      onDelete: 'set null',
    }),
    source: varchar('source', { length: 20 }).notNull().default('schedule'),
    reason: text('reason'),
    createdBy: varchar('created_by', { length: 50 }).references(() => users.id, {
      onDelete: 'set null',
    }),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
    expiresAt: timestamp('expires_at', { withTimezone: true }).notNull(),
  },
  (table) => [
    uniqueIndex('machine_exemptions_machine_schedule_expires_key')
      .on(table.machineId, table.scheduleId, table.expiresAt)
      .where(sql`${table.source} = 'schedule'`),
    uniqueIndex('machine_exemptions_machine_operational_expires_key')
      .on(table.machineId, table.expiresAt)
      .where(sql`${table.source} = 'operational' AND ${table.scheduleId} IS NULL`),
    index('machine_exemptions_classroom_expires_idx').on(table.classroomId, table.expiresAt),
    index('machine_exemptions_machine_expires_idx').on(table.machineId, table.expiresAt),
    check(
      'machine_exemptions_source_schedule_id_check',
      sql`${table.source} IN ('schedule', 'operational') AND ((${table.source} = 'schedule' AND ${table.scheduleId} IS NOT NULL) OR (${table.source} = 'operational' AND ${table.scheduleId} IS NULL))`
    ),
  ]
);
// =============================================================================
// Classroom App Requests and Approved Apps Tables
// =============================================================================

export const classroomAppRequests = pgTable(
  'classroom_app_requests',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    classroomId: varchar('classroom_id', { length: 50 })
      .notNull()
      .references(() => classrooms.id, { onDelete: 'cascade' }),
    publisherName: text('publisher_name').notNull(),
    productName: text('product_name').notNull(),
    displayName: varchar('display_name', { length: 255 }).notNull(),
    sampleBinary: varchar('sample_binary', { length: 255 }).notNull(),
    reason: text('reason'),
    clientVersion: varchar('client_version', { length: 50 }),
    status: varchar('status', { length: 20 }).default('pending').notNull(),
    requestCount: integer('request_count').default(1).notNull(),
    machineHostnames: text('machine_hostnames')
      .array()
      .default(sql`'{}'::text[]`)
      .notNull(),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
    updatedAt: timestamp('updated_at', { withTimezone: true }).defaultNow(),
    resolvedAt: timestamp('resolved_at', { withTimezone: true }),
    resolvedBy: varchar('resolved_by', { length: 255 }),
    resolutionNote: text('resolution_note'),
  },
  (table) => [
    uniqueIndex('classroom_app_requests_pending_unique')
      .on(table.classroomId, table.publisherName, table.productName)
      .where(sql`${table.status} = 'pending'`),
    index('classroom_app_requests_classroom_status_created_idx').on(
      table.classroomId,
      table.status,
      table.createdAt
    ),
  ]
);

export const classroomApprovedApps = pgTable(
  'classroom_approved_apps',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    classroomId: varchar('classroom_id', { length: 50 })
      .notNull()
      .references(() => classrooms.id, { onDelete: 'cascade' }),
    publisherName: text('publisher_name').notNull(),
    productName: text('product_name').notNull(),
    approvedBy: varchar('approved_by', { length: 255 }).notNull(),
    approvedAt: timestamp('approved_at', { withTimezone: true }).defaultNow(),
    sourceRequestId: varchar('source_request_id', { length: 50 }).references(
      () => classroomAppRequests.id,
      { onDelete: 'set null' }
    ),
  },
  (table) => [
    unique('classroom_approved_apps_classroom_publisher_product_key').on(
      table.classroomId,
      table.publisherName,
      table.productName
    ),
  ]
);

// =============================================================================
// User Favorite Classrooms Table
// =============================================================================

export const userFavoriteClassrooms = pgTable(
  'user_favorite_classrooms',
  {
    userId: varchar('user_id', { length: 50 })
      .notNull()
      .references(() => users.id, { onDelete: 'cascade' }),
    classroomId: varchar('classroom_id', { length: 50 })
      .notNull()
      .references(() => classrooms.id, { onDelete: 'cascade' }),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
  },
  (table) => [primaryKey({ columns: [table.userId, table.classroomId] })]
);

// =============================================================================
// Tokens Table (Refresh Token Blacklist)
// =============================================================================

export const tokens = pgTable(
  'tokens',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    userId: varchar('user_id', { length: 50 })
      .notNull()
      .references(() => users.id, { onDelete: 'cascade' }),
    tokenHash: varchar('token_hash', { length: 255 }).notNull(),
    expiresAt: timestamp('expires_at', { withTimezone: true }).notNull(),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
  },
  (table) => [index('tokens_expires_at_idx').on(table.expiresAt)]
);

// =============================================================================
// Windows Offline Installer Download References
// =============================================================================

export const windowsOfflineDownloadRefs = pgTable(
  'windows_offline_download_refs',
  {
    id: uuid('id').primaryKey().defaultRandom(),
    classroomId: varchar('classroom_id', { length: 50 })
      .notNull()
      .references(() => classrooms.id, { onDelete: 'cascade' }),
    classroomName: varchar('classroom_name', { length: 255 }).notNull(),
    createdBy: varchar('created_by', { length: 50 }).references(() => users.id, {
      onDelete: 'set null',
    }),
    referenceHash: varchar('reference_hash', { length: 64 }).notNull().unique(),
    artifactFileName: varchar('artifact_file_name', { length: 255 }).notNull(),
    artifactStorageFileName: varchar('artifact_storage_file_name', { length: 255 }).notNull(),
    artifactSha256: varchar('artifact_sha256', { length: 64 }).notNull(),
    artifactSize: bigint('artifact_size', { mode: 'number' }).notNull(),
    maxAttempts: integer('max_attempts').notNull(),
    usedAttempts: integer('used_attempts').default(0).notNull(),
    activeTransfers: integer('active_transfers').default(0).notNull(),
    expiresAt: timestamp('expires_at', { withTimezone: true }).notNull(),
    consumedAt: timestamp('consumed_at', { withTimezone: true }),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow().notNull(),
  },
  (table) => [
    index('windows_offline_download_refs_expires_idx').on(table.expiresAt),
    index('windows_offline_download_refs_classroom_idx').on(table.classroomId, table.createdAt),
  ]
);

export const windowsOfflineDownloadTransferLeases = pgTable(
  'windows_offline_download_transfer_leases',
  {
    id: uuid('id').primaryKey().defaultRandom(),
    downloadRefId: uuid('download_ref_id')
      .notNull()
      .references(() => windowsOfflineDownloadRefs.id, { onDelete: 'cascade' }),
    expiresAt: timestamp('expires_at', { withTimezone: true }).notNull(),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow().notNull(),
  },
  (table) => [
    index('windows_offline_transfer_leases_ref_idx').on(table.downloadRefId),
    index('windows_offline_transfer_leases_expires_idx').on(table.expiresAt),
  ]
);

// =============================================================================
// Classroom Enrollment Pins Table
// =============================================================================

export const classroomEnrollmentPins = pgTable(
  'classroom_enrollment_pins',
  {
    id: uuid('id').primaryKey().defaultRandom(),
    classroomId: varchar('classroom_id', { length: 50 })
      .notNull()
      .references(() => classrooms.id, { onDelete: 'cascade' }),
    pinHmac: varchar('pin_hmac', { length: 64 }).notNull().unique(),
    pinCiphertext: text('pin_ciphertext').notNull(),
    createdBy: varchar('created_by', { length: 50 }).references(() => users.id, {
      onDelete: 'set null',
    }),
    expiresAt: timestamp('expires_at', { withTimezone: true }).notNull(),
    revokedAt: timestamp('revoked_at', { withTimezone: true }),
    useCount: integer('use_count').default(0).notNull(),
    lastUsedAt: timestamp('last_used_at', { withTimezone: true }),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow().notNull(),
  },
  (table) => [
    index('classroom_enrollment_pins_classroom_created_idx').on(table.classroomId, table.createdAt),
    index('classroom_enrollment_pins_expires_idx').on(table.expiresAt),
  ]
);

// =============================================================================
// Settings Table
// =============================================================================

export const settings = pgTable('settings', {
  key: varchar('key', { length: 100 }).primaryKey(),
  value: text('value').notNull(),
  createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
  updatedAt: timestamp('updated_at', { withTimezone: true }).defaultNow(),
});

// =============================================================================
// Password Reset Tokens Table
// =============================================================================

export const passwordResetTokens = pgTable(
  'password_reset_tokens',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    userId: varchar('user_id', { length: 50 })
      .notNull()
      .references(() => users.id, { onDelete: 'cascade' }),
    tokenHash: varchar('token_hash', { length: 255 }).notNull(),
    expiresAt: timestamp('expires_at', { withTimezone: true }).notNull(),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
  },
  (table) => [index('password_reset_tokens_user_expires_idx').on(table.userId, table.expiresAt)]
);

export const emailVerificationTokens = pgTable(
  'email_verification_tokens',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    userId: varchar('user_id', { length: 50 })
      .notNull()
      .references(() => users.id, { onDelete: 'cascade' }),
    tokenHash: varchar('token_hash', { length: 255 }).notNull(),
    expiresAt: timestamp('expires_at', { withTimezone: true }).notNull(),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
  },
  (table) => [index('email_verification_tokens_user_expires_idx').on(table.userId, table.expiresAt)]
);

// =============================================================================
// Push Subscriptions Table
// =============================================================================

export const pushSubscriptions = pgTable(
  'push_subscriptions',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    userId: varchar('user_id', { length: 50 })
      .notNull()
      .references(() => users.id, { onDelete: 'cascade' }),
    // Deferred normalization: values are validated on write; '*' remains a deliberate wildcard sentinel.
    groupIds: text('group_ids').array().notNull(),
    // 'own' | 'all' | 'groups'; legacy/explicit group-list subscriptions remain 'groups'.
    scope: varchar('scope', { length: 20 }).default('groups').notNull(),
    endpoint: text('endpoint').unique().notNull(),
    p256dh: text('p256dh').notNull(),
    auth: text('auth').notNull(),
    userAgent: text('user_agent'),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
  },
  (table) => [
    index('push_subscriptions_user_id_idx').on(table.userId),
    index('push_subscriptions_group_ids_gin_idx').using('gin', table.groupIds),
  ]
);

// =============================================================================
// Health Reports Table
// =============================================================================

export const healthReports = pgTable(
  'health_reports',
  {
    id: uuid('id').primaryKey().defaultRandom(),
    hostname: varchar('hostname', { length: 255 }).notNull(),
    status: varchar('status', { length: 50 }).notNull(),
    dnsmasqRunning: integer('dnsmasq_running'), // 1=true, 0=false, null=unknown
    dnsResolving: integer('dns_resolving'), // 1=true, 0=false, null=unknown
    firewallActive: integer('firewall_active'), // 1=true, 0=false, null=unknown
    whitelistAgeHours: integer('whitelist_age_hours'), // null=unknown
    captivePortalMode: integer('captive_portal_mode'), // 1=true, 0=false, null=unknown
    healthReportFailStreak: integer('health_report_fail_streak'), // null=not reported
    failCount: integer('fail_count').default(0),
    actions: text('actions'),
    reasonCodes: text('reason_codes').array(), // null for pre-migration reports
    version: varchar('version', { length: 50 }),
    reportedAt: timestamp('reported_at', { withTimezone: true }).defaultNow(),
  },
  (table) => [index('health_reports_hostname_reported_at_idx').on(table.hostname, table.reportedAt)]
);

// =============================================================================
// Canary Agent Releases Table
// =============================================================================

// A canary release is a complete Windows agent file set stored in PostgreSQL
// (about 2.6 MB of source). Only one release per ring is active at a time; a
// newer publish retires the previous one. The signature is verified by the
// agent before any file is downloaded.
export const agentReleases = pgTable(
  'agent_releases',
  {
    build: varchar('build', { length: 64 }).primaryKey(),
    ring: varchar('ring', { length: 20 }).default('canary').notNull(),
    sourceSha: varchar('source_sha', { length: 64 }).notNull(),
    signature: text('signature').notNull(),
    status: varchar('status', { length: 20 }).default('active').notNull(),
    fileCount: integer('file_count').notNull(),
    publishedAt: timestamp('published_at', { withTimezone: true }).defaultNow(),
    retiredAt: timestamp('retired_at', { withTimezone: true }),
  },
  (table) => [
    check('agent_releases_ring_check', sql`${table.ring} IN ('canary')`),
    check('agent_releases_status_check', sql`${table.status} IN ('active', 'retired')`),
    index('agent_releases_ring_status_published_idx').on(
      table.ring,
      table.status,
      table.publishedAt
    ),
  ]
);

export const agentReleaseFiles = pgTable(
  'agent_release_files',
  {
    build: varchar('build', { length: 64 })
      .notNull()
      .references(() => agentReleases.build, { onDelete: 'cascade' }),
    path: varchar('path', { length: 512 }).notNull(),
    sha256: varchar('sha256', { length: 64 }).notNull(),
    size: integer('size').notNull(),
    content: bytea('content').notNull(),
  },
  (table) => [primaryKey({ columns: [table.build, table.path] })]
);

// One deterministic zip per release. The bytes are stored instead of rebuilt
// per request so the SHA-256 covered by the v2 signature is exactly what the
// agent downloads. Older releases keep working through /files/*path.
export const agentReleaseBundles = pgTable('agent_release_bundles', {
  build: varchar('build', { length: 64 })
    .primaryKey()
    .references(() => agentReleases.build, { onDelete: 'cascade' }),
  sha256: varchar('sha256', { length: 64 }).notNull(),
  size: integer('size').notNull(),
  fileCount: integer('file_count').notNull(),
  signature: text('signature'),
  content: bytea('content').notNull(),
});

// =============================================================================
// Whitelist Groups Table (Dashboard)
// =============================================================================

export const whitelistGroups = pgTable('whitelist_groups', {
  id: varchar('id', { length: 50 }).primaryKey(),
  name: varchar('name', { length: 100 }).unique().notNull(),
  displayName: varchar('display_name', { length: 255 }).notNull(),
  enabled: integer('enabled').default(1).notNull(),
  visibility: varchar('visibility', { length: 20 }).default('private').notNull(),
  ownerUserId: varchar('owner_user_id', { length: 50 }).references(() => users.id, {
    onDelete: 'set null',
  }),
  createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
  updatedAt: timestamp('updated_at', { withTimezone: true }).defaultNow(),
});

// =============================================================================
// Whitelist Rules Table (Dashboard)
// =============================================================================

export const whitelistRules = pgTable(
  'whitelist_rules',
  {
    id: varchar('id', { length: 50 }).primaryKey(),
    groupId: varchar('group_id', { length: 50 })
      .notNull()
      .references(() => whitelistGroups.id, { onDelete: 'cascade' }),
    type: varchar('type', { length: 50 }).notNull(), // 'whitelist' | 'blocked_subdomain' | 'blocked_path' | 'allowed_path'
    value: varchar('value', { length: 500 }).notNull(),
    enabled: integer('enabled').default(1).notNull(), // 1=activa (aplica en endpoint), 0=inhabilitada
    comment: text('comment'),
    createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
    expiresAt: timestamp('expires_at', { withTimezone: true }),
    boundClassroomId: varchar('bound_classroom_id', { length: 50 }).references(
      () => classrooms.id,
      {
        onDelete: 'set null',
      }
    ),
    boundGroupSource: varchar('bound_group_source', { length: 20 }), // 'manual' | 'schedule' | 'default'
    restoreDisabled: boolean('restore_disabled').default(false).notNull(),
  },
  (table) => [
    unique('whitelist_rules_group_type_value_key').on(table.groupId, table.type, table.value),
    check(
      'whitelist_rules_bound_group_source_expires_check',
      sql`${table.boundGroupSource} IS NULL OR ${table.expiresAt} IS NOT NULL`
    ),
    check(
      'whitelist_rules_restore_disabled_expires_check',
      sql`NOT ${table.restoreDisabled} OR ${table.expiresAt} IS NOT NULL`
    ),
    index('whitelist_rules_expires_idx')
      .on(table.expiresAt)
      .where(sql`${table.expiresAt} IS NOT NULL`),
  ]
);

// =============================================================================
// API Tokens Table (User-generated API keys)
// =============================================================================

export const apiTokens = pgTable('api_tokens', {
  id: varchar('id', { length: 50 }).primaryKey(),
  userId: varchar('user_id', { length: 50 })
    .notNull()
    .references(() => users.id, { onDelete: 'cascade' }),
  name: varchar('name', { length: 100 }).notNull(),
  tokenHash: varchar('token_hash', { length: 255 }).notNull(),
  lastFour: varchar('last_four', { length: 4 }).notNull(), // Last 4 chars for display
  lastUsedAt: timestamp('last_used_at', { withTimezone: true }),
  expiresAt: timestamp('expires_at', { withTimezone: true }),
  revokedAt: timestamp('revoked_at', { withTimezone: true }),
  createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
});

// =============================================================================
// Dashboard Users Table (Legacy dashboard auth)
// =============================================================================

export const dashboardUsers = pgTable('dashboard_users', {
  id: varchar('id', { length: 50 }).primaryKey(),
  username: varchar('username', { length: 100 }).unique().notNull(),
  passwordHash: varchar('password_hash', { length: 255 }).notNull(),
  role: varchar('role', { length: 50 }).default('admin'),
  createdAt: timestamp('created_at', { withTimezone: true }).defaultNow(),
  updatedAt: timestamp('updated_at', { withTimezone: true }).defaultNow(),
});

// =============================================================================
// Type Inference Helpers
// =============================================================================

export type User = typeof users.$inferSelect;
export type NewUser = typeof users.$inferInsert;

export type Role = typeof roles.$inferSelect;
export type NewRole = typeof roles.$inferInsert;

export type RoleGroup = typeof roleGroups.$inferSelect;
export type NewRoleGroup = typeof roleGroups.$inferInsert;

export type Request = typeof requests.$inferSelect;
export type NewRequest = typeof requests.$inferInsert;

export type Classroom = typeof classrooms.$inferSelect;
export type NewClassroom = typeof classrooms.$inferInsert;

export type Machine = typeof machines.$inferSelect;
export type NewMachine = typeof machines.$inferInsert;

export type Schedule = typeof schedules.$inferSelect;
export type NewSchedule = typeof schedules.$inferInsert;

export type MachineExemption = typeof machineExemptions.$inferSelect;
export type NewMachineExemption = typeof machineExemptions.$inferInsert;

export type ClassroomAppRequest = typeof classroomAppRequests.$inferSelect;
export type NewClassroomAppRequest = typeof classroomAppRequests.$inferInsert;
export type ClassroomApprovedApp = typeof classroomApprovedApps.$inferSelect;
export type NewClassroomApprovedApp = typeof classroomApprovedApps.$inferInsert;

export type Token = typeof tokens.$inferSelect;
export type NewToken = typeof tokens.$inferInsert;

export type Setting = typeof settings.$inferSelect;
export type NewSetting = typeof settings.$inferInsert;

export type PushSubscription = typeof pushSubscriptions.$inferSelect;
export type NewPushSubscription = typeof pushSubscriptions.$inferInsert;

export type HealthReport = typeof healthReports.$inferSelect;
export type NewHealthReport = typeof healthReports.$inferInsert;

export type AgentRelease = typeof agentReleases.$inferSelect;
export type NewAgentRelease = typeof agentReleases.$inferInsert;
export type AgentReleaseFile = typeof agentReleaseFiles.$inferSelect;
export type NewAgentReleaseFile = typeof agentReleaseFiles.$inferInsert;
export type AgentReleaseBundle = typeof agentReleaseBundles.$inferSelect;
export type NewAgentReleaseBundle = typeof agentReleaseBundles.$inferInsert;

export type ClassroomEnrollmentPin = typeof classroomEnrollmentPins.$inferSelect;
export type NewClassroomEnrollmentPin = typeof classroomEnrollmentPins.$inferInsert;

export type WhitelistGroup = typeof whitelistGroups.$inferSelect;
export type NewWhitelistGroup = typeof whitelistGroups.$inferInsert;

export type WhitelistRule = typeof whitelistRules.$inferSelect;
export type NewWhitelistRule = typeof whitelistRules.$inferInsert;

export type DashboardUser = typeof dashboardUsers.$inferSelect;
export type NewDashboardUser = typeof dashboardUsers.$inferInsert;

export type ApiToken = typeof apiTokens.$inferSelect;
export type NewApiToken = typeof apiTokens.$inferInsert;
