import { and, desc, eq, gt, isNotNull, isNull, lte, or, sql } from 'drizzle-orm';

import { config } from '../config.js';
import { db } from '../db/index.js';
import { classroomEnrollmentPins, classrooms } from '../db/schema.js';
import * as auth from '../lib/auth.js';
import {
  decryptEnrollmentPin,
  encryptEnrollmentPin,
  formatEnrollmentPin,
  generateEnrollmentPin,
  hashEnrollmentPin,
  normalizeEnrollmentPin,
  resolveEnrollmentPinSecret,
} from '../lib/enrollment-pin.js';
import { generateEnrollmentTokenWithExpiry } from '../lib/enrollment-token.js';
import type { JWTPayload } from '../types/index.js';

export const DEFAULT_ENROLLMENT_PIN_TTL_MS = 8 * 60 * 60 * 1000;
export const MAX_ENROLLMENT_PIN_EXCHANGE_TTL_SECONDS = 15 * 60;
export const ENROLLMENT_PIN_EXCHANGE_ERROR_MESSAGE = 'Invalid or expired enrollment PIN';

export type EnrollmentPinErrorCode =
  | 'FORBIDDEN'
  | 'NOT_FOUND'
  | 'MISCONFIGURED'
  | 'INVALID_OR_EXPIRED'
  | 'CONFLICT';

export class EnrollmentPinError extends Error {
  readonly code: EnrollmentPinErrorCode;

  constructor(code: EnrollmentPinErrorCode, message: string) {
    super(message);
    this.code = code;
    this.name = 'EnrollmentPinError';
  }
}

export interface ClassroomEnrollmentPinState {
  active: boolean;
  pin: string | null;
  expiresAt: string | null;
  useCount: number;
}

export interface EnrollmentPinRow {
  id: string;
  classroomId: string;
  pinHmac: string;
  pinCiphertext: string;
  createdBy: string | null;
  expiresAt: Date;
  revokedAt: Date | null;
  useCount: number;
  lastUsedAt: Date | null;
  createdAt: Date;
}

export interface EnrollmentPinClassroom {
  id: string;
  name: string;
  displayName: string;
  captivePortalDomains: string[] | null;
}

export interface InsertEnrollmentPinInput {
  classroomId: string;
  pinHmac: string;
  pinCiphertext: string;
  createdBy: string | null;
  expiresAt: Date;
}

export interface EnrollmentPinRepository {
  findClassroom(classroomId: string): Promise<EnrollmentPinClassroom | null>;
  findActiveByClassroom(classroomId: string, now: Date): Promise<EnrollmentPinRow | null>;
  findByHmac(pinHmac: string): Promise<EnrollmentPinRow | null>;
  revokeActiveForClassroom(classroomId: string, now: Date): Promise<number>;
  insertPin(input: InsertEnrollmentPinInput): Promise<EnrollmentPinRow>;
  markPinUsed(id: string, now: Date): Promise<EnrollmentPinRow | null>;
  deleteExpiredOrRevoked(now: Date): Promise<number>;
}

export interface EnrollmentPinExchangeData {
  classroomId: string;
  classroomName: string;
  enrollmentToken: string;
  expiresAt: string;
  captivePortalDomains: string[];
}

export type EnrollmentPinExchangeResult =
  | { ok: true; data: EnrollmentPinExchangeData }
  | {
      ok: false;
      error: {
        code: 'INVALID_OR_EXPIRED' | 'MISCONFIGURED';
        message: string;
      };
    };

export interface EnrollmentPinServiceDeps {
  repository?: EnrollmentPinRepository;
  now?: () => Date;
  secret?: string;
  ttlMs?: number;
  generatePin?: () => string;
  issueEnrollmentToken?: (
    classroomId: string,
    expiresInSeconds: number
  ) => {
    enrollmentToken: string;
    expiresAt: string;
  };
}

export interface EnrollmentPinService {
  getActiveClassroomPin(input: {
    classroomId: string;
    user: JWTPayload;
  }): Promise<ClassroomEnrollmentPinState>;
  issueClassroomPin(input: {
    classroomId: string;
    user: JWTPayload;
  }): Promise<ClassroomEnrollmentPinState>;
  revokeClassroomPin(input: {
    classroomId: string;
    user: JWTPayload;
  }): Promise<ClassroomEnrollmentPinState>;
  exchangeEnrollmentPin(input: { pin: string }): Promise<EnrollmentPinExchangeResult>;
  cleanupExpiredClassroomPins(input?: { now?: Date }): Promise<number>;
}

const INACTIVE_PIN_STATE: ClassroomEnrollmentPinState = {
  active: false,
  pin: null,
  expiresAt: null,
  useCount: 0,
};

function createDrizzleEnrollmentPinRepository(): EnrollmentPinRepository {
  return {
    async findClassroom(classroomId: string): Promise<EnrollmentPinClassroom | null> {
      const [row] = await db
        .select({
          id: classrooms.id,
          name: classrooms.name,
          displayName: classrooms.displayName,
          captivePortalDomains: classrooms.captivePortalDomains,
        })
        .from(classrooms)
        .where(eq(classrooms.id, classroomId))
        .limit(1);
      return row ?? null;
    },

    async findActiveByClassroom(classroomId: string, now: Date): Promise<EnrollmentPinRow | null> {
      const [row] = await db
        .select()
        .from(classroomEnrollmentPins)
        .where(
          and(
            eq(classroomEnrollmentPins.classroomId, classroomId),
            isNull(classroomEnrollmentPins.revokedAt),
            gt(classroomEnrollmentPins.expiresAt, now)
          )
        )
        .orderBy(desc(classroomEnrollmentPins.createdAt))
        .limit(1);
      return row ?? null;
    },

    async findByHmac(pinHmac: string): Promise<EnrollmentPinRow | null> {
      const [row] = await db
        .select()
        .from(classroomEnrollmentPins)
        .where(eq(classroomEnrollmentPins.pinHmac, pinHmac))
        .limit(1);
      return row ?? null;
    },

    async revokeActiveForClassroom(classroomId: string, now: Date): Promise<number> {
      const rows = await db
        .update(classroomEnrollmentPins)
        .set({ revokedAt: now })
        .where(
          and(
            eq(classroomEnrollmentPins.classroomId, classroomId),
            isNull(classroomEnrollmentPins.revokedAt)
          )
        )
        .returning({ id: classroomEnrollmentPins.id });
      return rows.length;
    },

    async insertPin(input: InsertEnrollmentPinInput): Promise<EnrollmentPinRow> {
      const [row] = await db
        .insert(classroomEnrollmentPins)
        .values({
          classroomId: input.classroomId,
          pinHmac: input.pinHmac,
          pinCiphertext: input.pinCiphertext,
          createdBy: input.createdBy,
          expiresAt: input.expiresAt,
        })
        .returning();
      if (!row) {
        throw new EnrollmentPinError('CONFLICT', 'Enrollment PIN could not be persisted');
      }
      return row;
    },

    async markPinUsed(id: string, now: Date): Promise<EnrollmentPinRow | null> {
      const [row] = await db
        .update(classroomEnrollmentPins)
        .set({
          useCount: sql`${classroomEnrollmentPins.useCount} + 1`,
          lastUsedAt: now,
        })
        .where(
          and(
            eq(classroomEnrollmentPins.id, id),
            isNull(classroomEnrollmentPins.revokedAt),
            gt(classroomEnrollmentPins.expiresAt, now)
          )
        )
        .returning();
      return row ?? null;
    },

    async deleteExpiredOrRevoked(now: Date): Promise<number> {
      const rows = await db
        .delete(classroomEnrollmentPins)
        .where(
          or(
            lte(classroomEnrollmentPins.expiresAt, now),
            isNotNull(classroomEnrollmentPins.revokedAt)
          )
        )
        .returning({ id: classroomEnrollmentPins.id });
      return rows.length;
    },
  };
}

function isUniqueConstraintViolation(error: unknown): boolean {
  if (typeof error !== 'object' || error === null) return false;
  const record = error as { code?: unknown; cause?: unknown };
  if (record.code === '23505') return true;
  if (typeof record.cause === 'object' && record.cause !== null) {
    return isUniqueConstraintViolation(record.cause);
  }
  return false;
}

function toActiveState(
  pin: string,
  expiresAt: Date,
  useCount: number
): ClassroomEnrollmentPinState {
  return {
    active: true,
    pin: formatEnrollmentPin(pin),
    expiresAt: expiresAt.toISOString(),
    useCount,
  };
}

function invalidPinResult(): EnrollmentPinExchangeResult {
  return {
    ok: false,
    error: {
      code: 'INVALID_OR_EXPIRED',
      message: ENROLLMENT_PIN_EXCHANGE_ERROR_MESSAGE,
    },
  };
}

export function createEnrollmentPinService(
  deps: EnrollmentPinServiceDeps = {}
): EnrollmentPinService {
  const repository = deps.repository ?? createDrizzleEnrollmentPinRepository();
  const now = deps.now ?? ((): Date => new Date());
  const ttlMs = deps.ttlMs ?? DEFAULT_ENROLLMENT_PIN_TTL_MS;
  const generatePin = deps.generatePin ?? generateEnrollmentPin;
  const issueToken: (
    classroomId: string,
    expiresInSeconds: number
  ) => {
    enrollmentToken: string;
    expiresAt: string;
  } =
    deps.issueEnrollmentToken ??
    ((
      classroomId: string,
      expiresInSeconds: number
    ): { enrollmentToken: string; expiresAt: string } =>
      generateEnrollmentTokenWithExpiry(classroomId, `${String(expiresInSeconds)}s`));

  function resolveSecret(): string {
    return deps.secret ?? resolveEnrollmentPinSecret(process.env, config.jwtSecret);
  }

  function assertAdmin(user: JWTPayload | null | undefined): void {
    if (!auth.isAdminToken(user)) {
      throw new EnrollmentPinError('FORBIDDEN', 'Admin access required');
    }
  }

  async function requireClassroom(classroomId: string): Promise<EnrollmentPinClassroom> {
    const classroom = await repository.findClassroom(classroomId);
    if (!classroom) {
      throw new EnrollmentPinError('NOT_FOUND', 'Classroom not found');
    }
    return classroom;
  }

  async function getActiveClassroomPin(input: {
    classroomId: string;
    user: JWTPayload;
  }): Promise<ClassroomEnrollmentPinState> {
    assertAdmin(input.user);
    await requireClassroom(input.classroomId);

    const currentNow = now();
    const row = await repository.findActiveByClassroom(input.classroomId, currentNow);
    if (!row) {
      return { ...INACTIVE_PIN_STATE };
    }

    let secret: string;
    try {
      secret = resolveSecret();
    } catch {
      throw new EnrollmentPinError('MISCONFIGURED', 'Enrollment PIN capability unavailable');
    }

    let pin: string;
    try {
      pin = decryptEnrollmentPin(row.pinCiphertext, row.classroomId, secret);
    } catch {
      throw new EnrollmentPinError('MISCONFIGURED', 'Enrollment PIN capability unavailable');
    }

    return toActiveState(pin, row.expiresAt, row.useCount);
  }

  async function issueClassroomPin(input: {
    classroomId: string;
    user: JWTPayload;
  }): Promise<ClassroomEnrollmentPinState> {
    assertAdmin(input.user);
    await requireClassroom(input.classroomId);

    let secret: string;
    try {
      secret = resolveSecret();
    } catch {
      throw new EnrollmentPinError('MISCONFIGURED', 'Enrollment PIN capability unavailable');
    }

    const issuedAt = now();
    const expiresAt = new Date(issuedAt.getTime() + ttlMs);
    await repository.revokeActiveForClassroom(input.classroomId, issuedAt);

    for (let attempt = 0; attempt < 5; attempt += 1) {
      const rawPin = generatePin();
      const normalized = normalizeEnrollmentPin(rawPin);
      try {
        const row = await repository.insertPin({
          classroomId: input.classroomId,
          pinHmac: hashEnrollmentPin(normalized, secret),
          pinCiphertext: encryptEnrollmentPin(normalized, input.classroomId, secret),
          createdBy: input.user.sub,
          expiresAt,
        });
        return toActiveState(normalized, row.expiresAt, row.useCount);
      } catch (error) {
        if (isUniqueConstraintViolation(error) && attempt < 4) continue;
        throw new EnrollmentPinError('CONFLICT', 'Enrollment PIN could not be issued');
      }
    }

    throw new EnrollmentPinError('CONFLICT', 'Enrollment PIN could not be issued');
  }

  async function revokeClassroomPin(input: {
    classroomId: string;
    user: JWTPayload;
  }): Promise<ClassroomEnrollmentPinState> {
    assertAdmin(input.user);
    await requireClassroom(input.classroomId);
    await repository.revokeActiveForClassroom(input.classroomId, now());
    return { ...INACTIVE_PIN_STATE };
  }

  async function exchangeEnrollmentPin(input: {
    pin: string;
  }): Promise<EnrollmentPinExchangeResult> {
    let normalized: string;
    try {
      normalized = normalizeEnrollmentPin(input.pin);
    } catch {
      return invalidPinResult();
    }

    let secret: string;
    try {
      secret = resolveSecret();
    } catch {
      return {
        ok: false,
        error: {
          code: 'MISCONFIGURED',
          message: 'Enrollment PIN capability unavailable',
        },
      };
    }

    const currentNow = now();
    let row: EnrollmentPinRow | null;
    try {
      row = await repository.findByHmac(hashEnrollmentPin(normalized, secret));
    } catch {
      return invalidPinResult();
    }

    if (!row) {
      return invalidPinResult();
    }
    if (row.revokedAt !== null || row.expiresAt.getTime() <= currentNow.getTime()) {
      return invalidPinResult();
    }

    const remainingMs = row.expiresAt.getTime() - currentNow.getTime();
    const ttlSeconds = Math.min(
      MAX_ENROLLMENT_PIN_EXCHANGE_TTL_SECONDS,
      Math.floor(remainingMs / 1000)
    );
    if (ttlSeconds <= 0) {
      return invalidPinResult();
    }

    let classroom: EnrollmentPinClassroom | null;
    try {
      classroom = await repository.findClassroom(row.classroomId);
    } catch {
      return invalidPinResult();
    }
    if (!classroom) {
      return invalidPinResult();
    }

    let updated: EnrollmentPinRow | null;
    try {
      updated = await repository.markPinUsed(row.id, currentNow);
    } catch {
      return invalidPinResult();
    }
    if (!updated) {
      return invalidPinResult();
    }

    try {
      const token = issueToken(row.classroomId, ttlSeconds);
      const captivePortalDomains = Array.isArray(classroom.captivePortalDomains)
        ? classroom.captivePortalDomains.filter(
            (domain): domain is string => typeof domain === 'string' && domain.length > 0
          )
        : [];
      return {
        ok: true,
        data: {
          classroomId: classroom.id,
          classroomName: classroom.name,
          enrollmentToken: token.enrollmentToken,
          expiresAt: token.expiresAt,
          captivePortalDomains,
        },
      };
    } catch {
      return {
        ok: false,
        error: {
          code: 'MISCONFIGURED',
          message: 'Enrollment PIN capability unavailable',
        },
      };
    }
  }

  async function cleanupExpiredClassroomPins(input?: { now?: Date }): Promise<number> {
    return repository.deleteExpiredOrRevoked(input?.now ?? now());
  }

  return {
    getActiveClassroomPin,
    issueClassroomPin,
    revokeClassroomPin,
    exchangeEnrollmentPin,
    cleanupExpiredClassroomPins,
  };
}

const defaultEnrollmentPinService = createEnrollmentPinService();

export function getActiveClassroomPin(input: {
  classroomId: string;
  user: JWTPayload;
}): Promise<ClassroomEnrollmentPinState> {
  return defaultEnrollmentPinService.getActiveClassroomPin(input);
}

export function issueClassroomPin(input: {
  classroomId: string;
  user: JWTPayload;
}): Promise<ClassroomEnrollmentPinState> {
  return defaultEnrollmentPinService.issueClassroomPin(input);
}

export function revokeClassroomPin(input: {
  classroomId: string;
  user: JWTPayload;
}): Promise<ClassroomEnrollmentPinState> {
  return defaultEnrollmentPinService.revokeClassroomPin(input);
}

export function exchangeEnrollmentPin(input: {
  pin: string;
}): Promise<EnrollmentPinExchangeResult> {
  return defaultEnrollmentPinService.exchangeEnrollmentPin(input);
}

export function cleanupExpiredClassroomPins(input?: { now?: Date }): Promise<number> {
  return defaultEnrollmentPinService.cleanupExpiredClassroomPins(input);
}
