/**
 * OpenPath - Strict Internet Access Control
 * Copyright (C) 2025 OpenPath Authors
 *
 * API Type Definitions
 * Re-exports shared types + API-specific types (JWT, Express, Config)
 */

// =============================================================================
// Re-export from @openpath/shared (single source of truth)
// =============================================================================

export {
  // Zod Schemas (for runtime validation)
  RequestStatus as RequestStatusSchema,
  UserRole as UserRoleSchema,
  MachineStatus as MachineStatusSchema,
  HealthStatus as HealthStatusSchema,
  DomainRequest as DomainRequestSchema,
  User as UserSchema,
  SafeUser as SafeUserSchema,
  SafeUserWithRoles as SafeUserWithRolesSchema,
  AuthUser as AuthUserSchema,
  Role as RoleSchema,
  RoleInfo as RoleInfoSchema,
  Classroom as ClassroomSchema,
  Machine as MachineSchema,
  Schedule as ScheduleSchema,
  OneOffSchedule as OneOffScheduleSchema,
  HealthReport as HealthReportSchema,
  PushSubscription as PushSubscriptionSchema,
  CreateRequestDTO as CreateRequestDTOSchema,
  UpdateRequestStatusDTO as UpdateRequestStatusDTOSchema,
  CreateUserDTO as CreateUserDTOSchema,
  LoginDTO as LoginDTOSchema,
  CreateClassroomDTO as CreateClassroomDTOSchema,
  CreateScheduleDTO as CreateScheduleDTOSchema,
  CreateOneOffScheduleDTO as CreateOneOffScheduleDTOSchema,
  UpdateOneOffScheduleDTO as UpdateOneOffScheduleDTOSchema,
  CreatePushSubscriptionDTO as CreatePushSubscriptionDTOSchema,
  getErrorMessage,
  normalize,
} from '@openpath/shared';

export type {
  // Types (inferred from Zod)
  RequestStatus,
  UserRole,
  MachineStatus,
  HealthStatus,
  DomainRequest,
  User,
  SafeUser,
  SafeUserWithRoles,
  AuthUser,
  Role,
  RoleInfo,
  Classroom,
  Machine,
  Schedule,
  OneOffSchedule,
  HealthReport,
  PushSubscription,
  // DTO Types
  CreateRequestDTO,
  UpdateRequestStatusDTO,
  CreateUserDTO,
  LoginDTO,
  CreateClassroomDTO,
  CreateScheduleDTO,
  CreateOneOffScheduleDTO,
  UpdateOneOffScheduleDTO,
  PushSubscriptionKeys,
  CreatePushSubscriptionDTO,
  // Response types
  APIResponseType,
  PaginatedResponse,
} from '@openpath/shared';

// Backwards compatibility alias
export type APIResponse<T = unknown> = import('@openpath/shared').APIResponseType<T>;

// =============================================================================
// JWT Types (API-specific)
// =============================================================================

import type { RoleInfo, User } from '@openpath/shared';

/**
 * User row needed to derive and verify a session credential.
 * The credential-bearing fields are required so SafeUser cannot be used by mistake.
 */
export type SessionUser = User & {
  passwordHash: string | undefined;
  googleId: string | undefined;
};

/**
 * JWT token payload - matches auth.ts implementation
 */
export interface JWTPayload {
  sub: string; // user id
  email: string;
  name: string;
  roles: RoleInfo[];
  type: 'access' | 'refresh';
  cred?: string;
  iat?: number;
  exp?: number;
}

/**
 * Decoded and validated JWT token
 */
export interface DecodedToken extends JWTPayload {
  isAdmin: boolean;
}

// =============================================================================
// API-specific Response Types
// =============================================================================

import type { AuthUser } from '@openpath/shared';

/**
 * Statistics response
 */
export interface StatsResponse {
  total: number;
  pending: number;
  approved: number;
  rejected: number;
}

/**
 * Login response
 */
export interface LoginResponse {
  accessToken: string;
  refreshToken: string;
  expiresIn: number;
  sessionTransport: 'token' | 'cookie';
  user: AuthUser;
}

// =============================================================================
// Express Extensions (API-specific)
// =============================================================================

import type { Request, Response, NextFunction } from 'express';

/**
 * Request with authenticated user
 */
export interface AuthenticatedRequest extends Request {
  user: DecodedToken;
  requestId?: string;
}

/**
 * Request with user's accessible groups
 */
export interface RequestWithGroups extends AuthenticatedRequest {
  userGroups: string[] | 'all';
}

/**
 * Express middleware type
 */
export type Middleware = (req: Request, res: Response, next: NextFunction) => void | Promise<void>;

/**
 * Authenticated middleware type
 */
export type AuthMiddleware = (
  req: AuthenticatedRequest,
  res: Response,
  next: NextFunction
) => void | Promise<void>;

// =============================================================================
// Configuration Types (API-specific)
// =============================================================================

/**
 * Environment configuration
 */
export interface Config {
  port: number;
  nodeEnv: 'development' | 'production' | 'test';
  jwtSecret: string;
  jwtExpiresIn: string;
  refreshExpiresIn: string;
  sharedSecret?: string;
  corsOrigins: string;
  dataDir: string;
  vapidPublicKey?: string;
  vapidPrivateKey?: string;
  vapidEmail?: string;
}
