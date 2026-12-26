import { z } from 'zod';

// =============================================================================
// Enum Types
// =============================================================================

export const RequestStatus = z.enum(['pending', 'approved', 'rejected']);

export const UserRole = z.enum(['admin', 'teacher', 'student']);
export const GroupVisibility = z.enum(['private', 'instance_public']);
export const ApprovalScope = z.enum(['host', 'family']);
/** Approvals whitelist the whole domain family unless the reviewer narrows it to the host. */
export const DEFAULT_APPROVAL_SCOPE = 'family' satisfies z.infer<typeof ApprovalScope>;
export const ApprovalDuration = z.enum(['permanent', 'class', '1h', '2h', 'end_of_day']);
export const DEFAULT_APPROVAL_DURATION = 'permanent' satisfies z.infer<typeof ApprovalDuration>;
export const RequestBlockCause = z.discriminatedUnion('kind', [
  z.object({ kind: z.literal('blocked_by_rule'), matchedRule: z.string() }),
  z.object({ kind: z.literal('already_allowed'), matchedRule: z.string() }),
  z.object({ kind: z.literal('disabled_in_whitelist'), matchedRule: z.string() }),
  z.object({ kind: z.literal('not_allowed') }),
]);
/** What the group's rules do with a reviewed domain right now, whatever was decided back then. */
export const RequestAccess = z.object({
  state: z.enum(['allowed', 'blocked', 'none']),
  /** Enabled rules that decide the state, broadest first; empty for `none`. */
  rules: z.array(z.string()),
  /** When the access ends; null when it is permanent or there is no access. */
  expiresAt: z.string().nullable(),
  /** The access ends with the class it was approved for, at `expiresAt` at the latest. */
  untilClassEnds: z.boolean(),
});
export const RevokeAccessMode = z.enum(['remove_rules', 'block_host']);
/** A rule that was taken out of a group, with the note and duration it had. */
export const RemovedRule = z.object({
  value: z.string().min(1).max(500),
  comment: z.string().nullable(),
  expiresAt: z.iso.datetime().nullable(),
  boundClassroomId: z.string().max(50).nullable(),
  boundGroupSource: z.enum(['manual', 'schedule', 'default']).nullable(),
  restoreDisabled: z.boolean(),
});
/** Everything needed to put back exactly what revoking an access changed. */
export const RequestAccessUndo = z.object({
  removedRules: z.array(RemovedRule).max(50),
  blockedHost: z.string().max(500).nullable(),
  /** The blocking rule was already in the group, disabled, before it was used for `blockedHost`. */
  blockWasDisabled: z.boolean(),
});
/** Everything needed to put a deleted rule back in its group as it was. */
export const DeletedRule = RemovedRule.extend({
  groupId: z.string().min(1).max(50),
  type: z.enum(['whitelist', 'blocked_subdomain', 'blocked_path', 'allowed_path']),
  enabled: z.boolean(),
});
/** Rules that one call can delete, and so the most that one undo can bring back. */
export const MAX_BULK_DELETE_RULES = 100;
export const RestoreRulesDTO = z.object({
  rules: z.array(DeletedRule).min(1).max(MAX_BULK_DELETE_RULES),
});
/** Requests whose history can be cleared in one call; clients send longer lists in parts. */
export const MAX_CLEAR_HISTORY_IDS = 500;
export const ClearRequestHistoryDTO = z.object({
  ids: z.array(z.string().min(1).max(50)).min(1).max(MAX_CLEAR_HISTORY_IDS),
});
export const MachineStatus = z.enum(['online', 'offline', 'unknown']);
export const HealthStatus = z.enum([
  'HEALTHY',
  'DEGRADED',
  'CRITICAL',
  'FAIL_OPEN',
  'STALE_FAILSAFE',
  'TAMPERED',
  'PROTECTED',
]);

// =============================================================================
// Entity Schemas
// =============================================================================

export const DomainRequest = z.object({
  id: z.string(),
  domain: z.string(),
  reason: z.string(),
  requesterEmail: z.string(),
  groupId: z.string(),
  source: z.string().optional(),
  machineHostname: z.string().nullable().optional(),
  originHost: z.string().nullable().optional(),
  originPage: z.string().nullable().optional(),
  clientVersion: z.string().nullable().optional(),
  errorType: z.string().nullable().optional(),
  blockCause: RequestBlockCause.optional(),
  classDurationAvailable: z.boolean().optional(),
  access: RequestAccess.optional(),

  status: RequestStatus,
  createdAt: z.string(),
  updatedAt: z.string(),
  resolvedAt: z.string().nullable(),
  resolvedBy: z.string().nullable(),
  resolutionNote: z.string().optional(),
});

export const User = z.object({
  id: z.string(),
  email: z.email(),
  name: z.string(),
  passwordHash: z.string().optional(),
  googleId: z.string().optional(),
  isActive: z.boolean(),
  emailVerified: z.boolean().optional(),
  createdAt: z.string(),
  updatedAt: z.string(),
});

export const SafeUser = User.omit({ passwordHash: true, googleId: true });

export const RoleInfo = z.object({
  role: UserRole,
  groupIds: z.array(z.string()),
});

export const SafeUserWithRoles = SafeUser.extend({
  roles: z.array(RoleInfo),
});

export const AuthUser = SafeUser.pick({
  id: true,
  email: true,
  name: true,
}).extend({
  emailVerified: z.boolean(),
  roles: z.array(RoleInfo),
});

export const Role = z.object({
  id: z.string(),
  userId: z.string(),
  role: UserRole,
  groupIds: z.array(z.string()),
  createdAt: z.string(),
  expiresAt: z.string().nullable(),
});

export const Classroom = z.object({
  id: z.string(),
  name: z.string(),
  displayName: z.string(),
  defaultGroupId: z.string().nullable(),
  activeGroupId: z.string().nullable(),
  activeGroupUnrestricted: z.boolean().default(false),
  captivePortalDomains: z.array(z.string()).default([]),
  currentGroupId: z.string().nullable().optional(),
  createdAt: z.string(),
  updatedAt: z.string(),
  // Optional computed/joined fields
  machines: z.array(z.lazy(() => Machine)).optional(),
  machineCount: z.number().optional(),
});

export const Machine = z.object({
  id: z.string(),
  hostname: z.string(),
  classroomId: z.string().nullable(),
  version: z.string().optional(),
  lastSeen: z.string().nullable(),
  status: MachineStatus,
  createdAt: z.string().optional(),
  updatedAt: z.string().optional(),
});

export const Schedule = z.object({
  id: z.string(),
  classroomId: z.string(),
  dayOfWeek: z.number().min(1).max(5), // 1=Mon, 5=Fri (weekdays only)
  startTime: z.string(),
  endTime: z.string(),
  groupId: z.string(),
  teacherId: z.string(),
  recurrence: z.string().optional().default('weekly'),
  createdAt: z.string(),
  updatedAt: z.string().optional(),
});

export const OneOffSchedule = z.object({
  id: z.string(),
  classroomId: z.string(),
  startAt: z.string(),
  endAt: z.string(),
  groupId: z.string(),
  teacherId: z.string(),
  recurrence: z.literal('one_off').optional().default('one_off'),
  createdAt: z.string(),
  updatedAt: z.string().optional(),
});

const HealthReasonCode = z.string().regex(/^[a-z][a-z0-9_]{2,63}$/);

export const HealthReport = z.object({
  id: z.string(),
  hostname: z.string(),
  status: HealthStatus,
  dnsmasqRunning: z.number().nullable().optional(), // 1=true, 0=false, null=unknown
  dnsResolving: z.number().nullable().optional(), // 1=true, 0=false, null=unknown
  failCount: z.number().default(0),
  actions: z.string().nullable().optional(),
  reasonCodes: z.array(HealthReasonCode).max(32).optional(),
  version: z.string().nullable().optional(),
  reportedAt: z.string(),
});

// =============================================================================
// Health Report Submit Input (agent wire format → API)
// =============================================================================

/**
 * Windows-only platform extension block (optional).
 * Sent by the Windows agent when AppLocker / browser-enforcement state is known.
 */
export const WindowsHealthExtension = z.object({
  // AppLocker / non-admin app-control policy state
  appLockerState: z.string().optional(),
  // Browser enforcement policy state (e.g. Firefox managed extension active)
  browserEnforcement: z.string().optional(),
});

/** Firefox managed-extension registration state as measured by the endpoint agent. */
export const FirefoxRegistrationHealth = z.object({
  /** Firefox profiles where the managed extension is registered and active. */
  registered: z.number().int().nonnegative(),
  /** Firefox profiles the agent expects to register (activation targets). */
  targetCount: z.number().int().nonnegative(),
  /** ISO-8601 UTC timestamp of the last registration verification. */
  lastCheckedAt: z.string().optional(),
});

/**
 * Canonical allowlist of flag-posture keys an agent may report. FLAT map —
 * no nesting, no free-form keys. Order here is the canonical display order.
 * The react-spa mirrors this list locally (never a runtime barrel import);
 * its test-only sync assert compares against this export.
 */
export const CONFIG_POSTURE_KEYS = [
  'ipv6FirewallEnabled',
  'sinkholeFastFail',
  'captivePortalScopedPassthrough',
  'rfc1918EgressMode',
  'allowSetEgressEnabled',
  'failureMode',
  'outboundEgressFloorEnabled',
  'vmInternet',
] as const;

export type ConfigPostureKey = (typeof CONFIG_POSTURE_KEYS)[number];

const configPostureValue = z.string().min(1).max(32);

/**
 * Effective flag/config posture reported by an endpoint agent. Every key is
 * optional (absent-on-platform keys are omitted); every value is the agent's
 * *effective* string value ("true"/"false", or a mode string such as
 * "all"/"restricted"/"protected"/"open"). Unknown keys are STRIPPED by zod's
 * default object behaviour, so free-form keys never reach storage — but the
 * report as a whole is not rejected, keeping the telemetry endpoint lenient.
 */
export const ConfigPosture = z.object({
  /** Linux IPV6_FIREWALL_ENABLED — "true"/"false". */
  ipv6FirewallEnabled: configPostureValue.optional(),
  /** Linux SINKHOLE_FAST_FAIL — "true"/"false". */
  sinkholeFastFail: configPostureValue.optional(),
  /** Linux CAPTIVE_PORTAL_SCOPED_PASSTHROUGH_ENABLED — "true"/"false". */
  captivePortalScopedPassthrough: configPostureValue.optional(),
  /** Linux RFC1918_EGRESS_MODE — "all"/"restricted". */
  rfc1918EgressMode: configPostureValue.optional(),
  /** Linux ALLOW_SET_EGRESS_ENABLED — "true"/"false". */
  allowSetEgressEnabled: configPostureValue.optional(),
  /** Linux FAILURE_MODE — "protected"/"open". */
  failureMode: configPostureValue.optional(),
  /** Windows config.json outboundEgressFloorEnabled — "true"/"false". */
  outboundEgressFloorEnabled: configPostureValue.optional(),
  /** Internet/USB of virtual machines — one of VM_INTERNET_POSTURES. */
  vmInternet: configPostureValue.optional(),
});

/**
 * Canonical health-report payload that agents POST to
 * POST /trpc/healthReports.submit.
 *
 * Canonical fields (new, v1.3+):
 *   dnsState          – boolean: DNS resolution is working
 *   firewallState     – boolean: outbound-DNS firewall rules are active
 *   whitelistAgeHours – number:  hours since whitelist was last fetched
 *   captivePortalMode – boolean: captive-portal bypass mode is active
 *   agentVersion      – string:  canonical alias for `version`
 *   platform          – "linux" | "windows"
 *
 * Legacy fields (present since v1.0, both platforms already send these
 * names — no rename needed):
 *   dnsmasqRunning    – boolean: DNS daemon is running  (≈ dnsState on Linux)
 *   dnsResolving      – boolean: DNS query succeeded    (≈ dnsState)
 *   version           – string:  agent version          (≈ agentVersion)
 *
 * Alias policy: `agentVersion` is the canonical name; the API accepts the
 * legacy `version` field and uses it when `agentVersion` is absent.
 * Both `dnsmasqRunning` and `dnsResolving` are kept alongside the new
 * `dnsState` to preserve backward-compatibility with deployed agents.
 * Unknown extra fields are passed through (z.looseObject) so future agent
 * additions never cause a hard API rejection on this telemetry endpoint.
 */
export const HealthReportSubmitInput = z.looseObject({
  // ── required base ────────────────────────────────────────────────────────
  hostname: z.string().min(1),
  status: z.string().min(1),

  // ── canonical fields (new in v1.3) ───────────────────────────────────────
  /** True when the DNS pipeline (daemon running + resolving) is healthy. */
  dnsState: z.boolean().optional(),
  /** True when outbound-DNS firewall rules are in place. */
  firewallState: z.boolean().optional(),
  /** Hours since the whitelist was last successfully fetched (fractional ok). */
  whitelistAgeHours: z.number().nonnegative().optional(),
  /** True when captive-portal bypass mode is currently active. */
  captivePortalMode: z.boolean().optional(),
  /** Canonical agent version string (alias for legacy `version`). */
  agentVersion: z.string().optional(),
  /** Originating platform – allows server-side fanout without field guessing. */
  platform: z.enum(['linux', 'windows']).optional(),
  /** Firefox managed-extension registration state (optional; Linux agent). */
  firefoxRegistration: FirefoxRegistrationHealth.optional(),

  /** Effective flag/config posture (optional; allowlisted keys only — see ConfigPosture). */
  configPosture: ConfigPosture.optional(),
  /** Consecutive failed health-report deliveries before this (successful) one. */
  healthReportFailStreak: z.number().int().nonnegative().optional(),
  /** Stable, non-secret endpoint health findings (bounded for the wire contract). */
  reasonCodes: z.array(HealthReasonCode).max(32).optional(),

  // ── legacy fields kept for backward-compat with deployed agents ──────────
  // Both Linux and Windows already send these exact names; do NOT remove.
  /** Legacy wire alias (prefer dnsState in new code); kept for deployed-agent compatibility. */
  dnsmasqRunning: z.boolean().optional(),
  /** Legacy wire alias (prefer dnsState in new code); kept for deployed-agent compatibility. */
  dnsResolving: z.boolean().optional(),
  failCount: z.number().int().nonnegative().optional(),
  actions: z.string().optional(),
  /** Legacy wire alias (prefer agentVersion in new code); kept for deployed-agent compatibility. */
  version: z.string().optional(),

  // ── Windows platform extension block ────────────────────────────────────
  // Sent only by the Windows agent; ignored by Linux consumers.
  windows: WindowsHealthExtension.optional(),
});

export type HealthReportSubmitInput = z.infer<typeof HealthReportSubmitInput>;
export type WindowsHealthExtension = z.infer<typeof WindowsHealthExtension>;
export type ConfigPosture = z.infer<typeof ConfigPosture>;
export type FirefoxRegistrationHealth = z.infer<typeof FirefoxRegistrationHealth>;

export const PushSubscription = z.object({
  id: z.string(),
  userId: z.string(),
  groupIds: z.array(z.string()),
  endpoint: z.string(),
  p256dh: z.string(),
  auth: z.string(),
  userAgent: z.string().nullable().optional(),
  createdAt: z.string(),
});

// =============================================================================
// TypeScript Type Exports (inferred from Zod schemas)
// =============================================================================

export type RequestStatus = z.infer<typeof RequestStatus>;

export type UserRole = z.infer<typeof UserRole>;
export type GroupVisibility = z.infer<typeof GroupVisibility>;
export type ApprovalScope = z.infer<typeof ApprovalScope>;
export type ApprovalDuration = z.infer<typeof ApprovalDuration>;
export type RequestBlockCause = z.infer<typeof RequestBlockCause>;
export type RequestAccess = z.infer<typeof RequestAccess>;
export type RevokeAccessMode = z.infer<typeof RevokeAccessMode>;
export type RemovedRule = z.infer<typeof RemovedRule>;
export type RequestAccessUndo = z.infer<typeof RequestAccessUndo>;
export type DeletedRule = z.infer<typeof DeletedRule>;
export type MachineStatus = z.infer<typeof MachineStatus>;
export type HealthStatus = z.infer<typeof HealthStatus>;

export type DomainRequest = z.infer<typeof DomainRequest>;
export type User = z.infer<typeof User>;
export type SafeUser = z.infer<typeof SafeUser>;
export type RoleInfo = z.infer<typeof RoleInfo>;
export type SafeUserWithRoles = z.infer<typeof SafeUserWithRoles>;
export type AuthUser = z.infer<typeof AuthUser>;
export type Role = z.infer<typeof Role>;
export type Classroom = z.infer<typeof Classroom>;
export type Machine = z.infer<typeof Machine>;
export type Schedule = z.infer<typeof Schedule>;
export type OneOffSchedule = z.infer<typeof OneOffSchedule>;
export type HealthReport = z.infer<typeof HealthReport>;
export type PushSubscription = z.infer<typeof PushSubscription>;

// =============================================================================
// API Response Types
// =============================================================================

export const APIResponse = <T extends z.ZodType>(
  dataSchema: T
): z.ZodObject<{
  success: z.ZodBoolean;
  data: z.ZodOptional<T>;
  error: z.ZodOptional<z.ZodString>;
  code: z.ZodOptional<z.ZodString>;
  message: z.ZodOptional<z.ZodString>;
}> =>
  z.object({
    success: z.boolean(),
    data: dataSchema.optional(),
    error: z.string().optional(),
    code: z.string().optional(),
    message: z.string().optional(),
  });

export interface APIResponseType<T = unknown> {
  success: boolean;
  data?: T;
  error?: string;
  code?: string;
  message?: string;
}

export interface PaginatedResponse<T> extends APIResponseType<T[]> {
  total: number;
  page: number;
  limit: number;
  hasMore: boolean;
}

// =============================================================================
// DTO Schemas
// =============================================================================

// Enhanced domain validation regex:
// - Each label: 1-63 chars, alphanumeric with hyphens (not at start/end)
// - TLD: 2-63 chars, letters only
// - Total length: max 253 chars (validated separately via refine)
// - Supports wildcards (*.domain.com) for whitelist patterns
const DOMAIN_REGEX =
  /^(?:\*\.)?(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$/;

export const DomainSchema = z
  .string()
  .min(4, 'Domain too short')
  .max(253, 'Domain exceeds maximum length of 253 characters')
  .refine(
    (domain) => domain === 'localhost' || domain === 'file://' || DOMAIN_REGEX.test(domain),
    'Invalid domain format'
  )
  .refine((domain) => !domain.includes('..'), 'Domain cannot contain consecutive dots')
  .refine((domain) => {
    // Validate each label length (max 63 chars)
    const labels = domain.replace(/^\*\./, '').split('.');
    return labels.every((label) => label.length <= 63);
  }, 'Each domain label must be 63 characters or less')
  .refine((domain) => {
    const normalized = domain.toLowerCase();
    return normalized !== '*.localhost' && !normalized.endsWith('.localhost');
  }, 'Use the localhost rule instead of localhost subdomains');

export const CreateRequestDTO = z
  .object({
    domain: DomainSchema,
    reason: z.string().optional(),
    requesterEmail: z.email().optional(),
    groupId: z.string().optional(),

    source: z.string().max(50).optional(),
    machineHostname: z.string().max(255).optional(),
    originHost: z.string().max(255).optional(),
    originPage: z.string().max(2048).optional(),
    clientVersion: z.string().max(50).optional(),
    errorType: z.string().max(100).optional(),
  })
  .strict();

export const UpdateRequestStatusDTO = z.object({
  status: z.enum(['approved', 'rejected']),
  note: z.string().optional(),
});

export const StrongPasswordSchema = z
  .string()
  .min(8, 'Password must be at least 8 characters')
  .max(128, 'Password must be at most 128 characters')
  .regex(/[a-z]/, 'Password must include at least one lowercase letter')
  .regex(/[A-Z]/, 'Password must include at least one uppercase letter')
  .regex(/\d/, 'Password must include at least one number');

export const CreateUserDTO = z.object({
  email: z.email(),
  name: z.string().min(1),
  password: StrongPasswordSchema,
});

export const LoginDTO = z.object({
  email: z.email(),
  password: z.string().min(8),
});

export const CreateClassroomDTO = z.object({
  name: z.string().min(1),
  displayName: z.string().optional(),
  captivePortalDomains: z.array(z.string()).optional(),
});

export const CreateScheduleDTO = z.object({
  classroomId: z.string(),
  dayOfWeek: z.number().min(1).max(5), // 1=Mon, 5=Fri (weekdays only)
  startTime: z.string(),
  endTime: z.string(),
  groupId: z.string(),
  teacherId: z.string(),
  recurrence: z.string().optional(),
});

export const CreateOneOffScheduleDTO = z.object({
  classroomId: z.string(),
  startAt: z.string(),
  endAt: z.string(),
  groupId: z.string(),
  teacherId: z.string(),
  recurrence: z.literal('one_off').optional(),
});

export const UpdateOneOffScheduleDTO = z.object({
  id: z.string(),
  startAt: z.string().optional(),
  endAt: z.string().optional(),
  groupId: z.string().min(1).optional(),
});

export const PushSubscriptionKeys = z.object({
  p256dh: z.string(),
  auth: z.string(),
});

export const CreatePushSubscriptionDTO = z.object({
  endpoint: z.string().min(1),
  keys: PushSubscriptionKeys,
  expirationTime: z.number().nullable().optional(),
  userAgent: z.string().optional(),
});

// GitHub API response schemas (for SPA OAuth)
export const GitHubUser = z.object({
  id: z.number(),
  login: z.string(),
  avatar_url: z.string().optional(),
  name: z.string().nullable().optional(),
  email: z.string().nullable().optional(),
});

export const GitHubRepoPermissions = z.object({
  permissions: z
    .object({
      admin: z.boolean(),
      push: z.boolean(),
      pull: z.boolean(),
    })
    .optional(),
});

// DTO Types
export type CreateRequestDTO = z.infer<typeof CreateRequestDTO>;
export type UpdateRequestStatusDTO = z.infer<typeof UpdateRequestStatusDTO>;
export type CreateUserDTO = z.infer<typeof CreateUserDTO>;
export type LoginDTO = z.infer<typeof LoginDTO>;
export type CreateClassroomDTO = z.infer<typeof CreateClassroomDTO>;
export type CreateScheduleDTO = z.infer<typeof CreateScheduleDTO>;
export type CreateOneOffScheduleDTO = z.infer<typeof CreateOneOffScheduleDTO>;
export type UpdateOneOffScheduleDTO = z.infer<typeof UpdateOneOffScheduleDTO>;
export type PushSubscriptionKeys = z.infer<typeof PushSubscriptionKeys>;
export type CreatePushSubscriptionDTO = z.infer<typeof CreatePushSubscriptionDTO>;
export type GitHubUser = z.infer<typeof GitHubUser>;
export type GitHubRepoPermissions = z.infer<typeof GitHubRepoPermissions>;
