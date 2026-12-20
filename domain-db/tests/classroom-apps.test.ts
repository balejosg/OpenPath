import assert from 'node:assert/strict';
import { describe, test } from 'node:test';
import { PgDialect } from 'drizzle-orm/pg-core';

import { fakeExecutor } from './helpers/fake-executor.js';
import {
  ClassroomAppError,
  approveClassroomAppRequest,
  getClassroomAppRequestStatus,
  listClassroomAppRequests,
  listClassroomApprovedApps,
  rejectClassroomAppRequest,
  removeClassroomApprovedApp,
  submitClassroomAppRequest,
} from '../src/classroom-apps.js';

const VSCODE_PUBLISHER = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US';
const VSCODE_PRODUCT = 'VISUAL STUDIO CODE';
const WINDOWS_PRODUCT = 'MICROSOFT® WINDOWS® OPERATING SYSTEM';

const dialect = new PgDialect();

function sqlText(value: unknown): string {
  return dialect.sqlToQuery(value as Parameters<PgDialect['sqlToQuery']>[0]).sql;
}

function submitInput(overrides: Record<string, unknown> = {}): {
  classroomId: string;
  machineHostname: string;
  publisherName: string;
  productName: string;
  displayName: string;
  sampleBinary: string;
  reason?: string;
  clientVersion?: string;
} {
  return {
    classroomId: 'classroom-1',
    machineHostname: 'pc01',
    publisherName: VSCODE_PUBLISHER,
    productName: VSCODE_PRODUCT,
    displayName: 'Visual Studio Code',
    sampleBinary: 'Code.exe',
    reason: 'Clase de programación',
    clientVersion: '1.0.0',
    ...overrides,
  };
}

function assertErrorCode(error: unknown, code: string): boolean {
  return error instanceof ClassroomAppError && error.code === code;
}

void describe('classroom apps domain primitives', () => {
  void test('submit aggregates onto the pending request with a partial unique target', async () => {
    const { executor, fake } = fakeExecutor([
      [],
      [{ id: 'appreq-1', inserted: true }],
      [],
      [{ id: 'appreq-1', inserted: false }],
    ]);

    const first = await submitClassroomAppRequest(executor, submitInput());
    const second = await submitClassroomAppRequest(
      executor,
      submitInput({ machineHostname: 'pc02' })
    );

    assert.deepEqual(first, { requestId: 'appreq-1', status: 'pending', aggregated: false });
    assert.deepEqual(second, { requestId: 'appreq-1', status: 'pending', aggregated: true });

    const insertQuery = fake.trace.filter((entry) => entry.kind === 'insert')[1];
    assert.ok(insertQuery);
    const conflict = insertQuery.onConflictDoUpdate as {
      target?: unknown;
      targetWhere?: unknown;
      set?: Record<string, unknown>;
    };
    assert.ok(conflict?.target);
    assert.match(sqlText(conflict.targetWhere), /status.*pending/i);
    assert.match(sqlText(conflict.set?.requestCount), /request_count.*\+.*1/i);
    assert.match(sqlText(conflict.set?.machineHostnames), /array_append/i);
    assert.match(sqlText(conflict.set?.machineHostnames), /ANY/i);

    const insertedValues = insertQuery.values as { machineHostnames: string[] };
    assert.deepEqual(insertedValues.machineHostnames, ['pc02']);
  });

  void test('submit normalizes reason and preserves the first non-empty reason when aggregating', async () => {
    const { executor, fake } = fakeExecutor([
      [],
      [{ id: 'appreq-1', inserted: true }],
      [],
      [{ id: 'appreq-1', inserted: false }],
    ]);

    await submitClassroomAppRequest(
      executor,
      submitInput({ machineHostname: 'pc01', reason: '   ' })
    );
    await submitClassroomAppRequest(
      executor,
      submitInput({ machineHostname: 'pc02', reason: '  Práctica 3  ' })
    );

    const inserts = fake.trace.filter((entry) => entry.kind === 'insert');
    const firstValues = inserts[0]?.values as { reason: string | null };
    const secondValues = inserts[1]?.values as { reason: string | null };
    assert.equal(firstValues.reason, null);
    assert.equal(secondValues.reason, 'Práctica 3');
    const conflict = inserts[1]?.onConflictDoUpdate as {
      set?: Record<string, unknown>;
    };
    assert.match(sqlText(conflict.set?.reason), /COALESCE/i);
    assert.match(sqlText(conflict.set?.reason), /reason/i);
  });

  void test('submit of an already approved app returns already_approved without inserting', async () => {
    const { executor, fake } = fakeExecutor([
      [
        {
          id: 'app-1',
          classroomId: 'classroom-1',
          publisherName: VSCODE_PUBLISHER,
          productName: VSCODE_PRODUCT,
        },
      ],
    ]);

    const result = await submitClassroomAppRequest(executor, submitInput());

    assert.deepEqual(result, { requestId: null, status: 'already_approved', aggregated: false });
    assert.equal(
      fake.trace.some((entry) => entry.kind === 'insert'),
      false
    );
  });

  void test('submit and approve reject never-approvable products', async () => {
    const submitFake = fakeExecutor([]);
    await assert.rejects(
      () =>
        submitClassroomAppRequest(
          submitFake.executor,
          submitInput({ productName: WINDOWS_PRODUCT })
        ),
      (error: unknown) => assertErrorCode(error, 'NEVER_APPROVABLE')
    );

    const approveFake = fakeExecutor([
      [
        {
          id: 'appreq-win',
          classroomId: 'classroom-1',
          publisherName: VSCODE_PUBLISHER,
          productName: WINDOWS_PRODUCT,
          status: 'pending',
        },
      ],
    ]);
    await assert.rejects(
      () =>
        approveClassroomAppRequest(approveFake.executor, {
          requestId: 'appreq-win',
          approvedBy: 'teacher@example.com',
        }),
      (error: unknown) => assertErrorCode(error, 'NEVER_APPROVABLE')
    );
  });

  void test('submit rejects an unsigned identity', async () => {
    const { executor } = fakeExecutor([]);
    await assert.rejects(
      () => submitClassroomAppRequest(executor, submitInput({ publisherName: '-' })),
      (error: unknown) => assertErrorCode(error, 'BAD_REQUEST')
    );
  });

  void test('approve marks the request approved and inserts the app with ON CONFLICT DO NOTHING', async () => {
    const pending = {
      id: 'appreq-1',
      classroomId: 'classroom-1',
      publisherName: VSCODE_PUBLISHER,
      productName: VSCODE_PRODUCT,
      status: 'pending',
    };
    const { executor, fake } = fakeExecutor([
      [pending],
      [{ id: 'appreq-1', classroomId: 'classroom-1' }],
      [{ id: 'app-1' }],
    ]);

    const result = await approveClassroomAppRequest(executor, {
      requestId: 'appreq-1',
      approvedBy: 'teacher@example.com',
    });

    assert.deepEqual(result, { classroomId: 'classroom-1', approvedAppId: 'app-1' });
    const update = fake.trace.find((entry) => entry.kind === 'update');
    assert.equal((update?.set as { status: string }).status, 'approved');
    assert.equal((update?.set as { resolvedBy: string }).resolvedBy, 'teacher@example.com');
    const insert = fake.trace.find((entry) => entry.kind === 'insert');
    assert.equal(insert?.onConflictDoNothing, true);
    const values = insert?.values as {
      publisherName: string;
      productName: string;
      sourceRequestId: string;
      approvedBy: string;
    };
    assert.equal(values.publisherName, VSCODE_PUBLISHER);
    assert.equal(values.productName, VSCODE_PRODUCT);
    assert.equal(values.sourceRequestId, 'appreq-1');
    assert.equal(values.approvedBy, 'teacher@example.com');
  });

  void test('approve rejects a request that is not pending', async () => {
    const { executor } = fakeExecutor([
      [
        {
          id: 'appreq-1',
          classroomId: 'classroom-1',
          publisherName: VSCODE_PUBLISHER,
          productName: VSCODE_PRODUCT,
          status: 'approved',
        },
      ],
    ]);

    await assert.rejects(
      () =>
        approveClassroomAppRequest(executor, {
          requestId: 'appreq-1',
          approvedBy: 'teacher@example.com',
        }),
      (error: unknown) => assertErrorCode(error, 'CONFLICT')
    );
  });

  void test('get request status returns null for another classroom', async () => {
    const { executor } = fakeExecutor([[]]);
    const result = await getClassroomAppRequestStatus(executor, {
      requestId: 'appreq-1',
      classroomId: 'classroom-other',
    });
    assert.equal(result, null);
  });

  void test('get request status returns status and resolution note', async () => {
    const { executor } = fakeExecutor([
      [{ status: 'rejected', resolutionNote: 'No corresponde a clase' }],
    ]);
    const result = await getClassroomAppRequestStatus(executor, {
      requestId: 'appreq-1',
      classroomId: 'classroom-1',
    });
    assert.deepEqual(result, { status: 'rejected', resolutionNote: 'No corresponde a clase' });
  });

  void test('preserves registered and accented characters byte for byte in inserts', async () => {
    const publisherName = 'O=EXAMPLE® CORPORATION, C=ES';
    const productName = 'APLICACIÓN ÑANDÚ™';
    const { executor, fake } = fakeExecutor([[], [{ id: 'appreq-1', inserted: true }]]);

    await submitClassroomAppRequest(executor, submitInput({ publisherName, productName }));

    const insert = fake.trace.find((entry) => entry.kind === 'insert');
    const values = insert?.values as { publisherName: string; productName: string };
    assert.equal(values.publisherName, publisherName);
    assert.equal(values.productName, productName);
  });

  void test('lists approved apps and requests with expected filters', async () => {
    const approvedFake = fakeExecutor([[{ id: 'app-1', productName: VSCODE_PRODUCT }]]);
    await listClassroomApprovedApps(approvedFake.executor, 'classroom-1');
    assert.equal(approvedFake.fake.trace[0]?.kind, 'select');
    assert.ok(approvedFake.fake.trace[0]?.orderBy);

    const requestsFake = fakeExecutor([[{ id: 'appreq-1', status: 'pending' }]]);
    const rows = await listClassroomAppRequests(requestsFake.executor, {
      classroomIds: ['classroom-1'],
      status: 'pending',
    });
    assert.equal(rows.length, 1);
    assert.equal(requestsFake.fake.trace[0]?.kind, 'select');
  });

  void test('reject updates status and note; remove deletes and returns classroom', async () => {
    const rejectFake = fakeExecutor([
      [{ id: 'appreq-1', classroomId: 'classroom-1', status: 'pending' }],
      [{ id: 'appreq-1' }],
    ]);
    const rejected = await rejectClassroomAppRequest(rejectFake.executor, {
      requestId: 'appreq-1',
      resolvedBy: 'teacher@example.com',
      note: 'No corresponde',
    });
    assert.deepEqual(rejected, { classroomId: 'classroom-1' });
    const update = rejectFake.fake.trace.find((entry) => entry.kind === 'update');
    assert.equal((update?.set as { status: string }).status, 'rejected');
    assert.equal((update?.set as { resolutionNote: string }).resolutionNote, 'No corresponde');

    const removeFake = fakeExecutor([[{ classroomId: 'classroom-1' }]]);
    const removed = await removeClassroomApprovedApp(removeFake.executor, {
      approvedAppId: 'app-1',
    });
    assert.deepEqual(removed, { classroomId: 'classroom-1' });
    assert.equal(removeFake.fake.trace[0]?.kind, 'delete');
  });
});
