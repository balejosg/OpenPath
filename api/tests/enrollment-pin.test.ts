import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { TRPCError } from '@trpc/server';

import type { Context } from '../src/trpc/context.js';
import { appRouter } from '../src/trpc/routers/index.js';

const teacherUser = {
  sub: 'teacher-1',
  email: 'teacher@example.test',
  name: 'Teacher',
  roles: [{ role: 'teacher' as const, groupIds: ['group-1'] }],
  type: 'access' as const,
};

function createContext(user: typeof teacherUser | null): Context {
  return {
    user,
    token: 'test-token',
    req: { headers: {}, protocol: 'https', get: () => 'api.example.test' },
    res: {},
    authFailure: null,
  } as unknown as Context;
}

void describe('enrollment PIN and installer admin authorization', () => {
  void test('teacher receives FORBIDDEN from getActivePin, generatePin, and revokePin', async () => {
    const caller = appRouter.createCaller(createContext(teacherUser));

    const actions: (() => Promise<unknown>)[] = [
      (): Promise<unknown> => caller.enrollmentPin.getActivePin({ classroomId: 'classroom-1' }),
      (): Promise<unknown> => caller.enrollmentPin.generatePin({ classroomId: 'classroom-1' }),
      (): Promise<unknown> => caller.enrollmentPin.revokePin({ classroomId: 'classroom-1' }),
    ];
    for (const action of actions) {
      await assert.rejects(
        action,
        (error: unknown) => error instanceof TRPCError && error.code === 'FORBIDDEN'
      );
    }
  });

  void test('teacher receives FORBIDDEN from windowsOfflineInstaller.generate', async () => {
    const caller = appRouter.createCaller(createContext(teacherUser));
    await assert.rejects(
      () => caller.windowsOfflineInstaller.generate({ classroomId: 'classroom-1' }),
      (error: unknown) => error instanceof TRPCError && error.code === 'FORBIDDEN'
    );
  });
});
