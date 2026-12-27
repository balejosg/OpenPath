import assert from 'node:assert/strict';
import { resolve } from 'node:path';
import { describe, it } from 'node:test';

import {
  annotateRequestLog,
  createRequestLog,
  currentRequestLog,
  describeErrorOrigin,
  readReason,
  runWithRequestLog,
  scrubLogText,
  scrubLogValue,
  withReason,
} from '../src/request-log.js';

const nextTick = (): Promise<void> => new Promise((done) => setImmediate(done));

function errorWithStack(error: Error, ...frames: string[]): Error {
  error.stack = [
    `${error.name}: ${error.message}`,
    ...frames.map((frame) => `    at ${frame}`),
  ].join('\n');
  return error;
}

void describe('per-request log store', () => {
  void it('ignores annotations made outside a request', () => {
    annotateRequestLog({ 'openpath.group.id': 'group-1' });
    assert.equal(currentRequestLog(), undefined);
  });

  void it('keeps the last value of each field, across awaits, per request', async () => {
    const first = createRequestLog();
    const second = createRequestLog();

    await Promise.all([
      runWithRequestLog(first, async () => {
        annotateRequestLog({ 'openpath.group.id': 'old', 'openpath.machine.id': 'machine-1' });
        await nextTick();
        annotateRequestLog({ 'openpath.group.id': 'new', 'openpath.machine.id': undefined });
      }),
      runWithRequestLog(second, async () => {
        await nextTick();
        annotateRequestLog({ 'openpath.group.id': 'other' });
      }),
    ]);

    assert.deepEqual(first.fields(), {
      'openpath.group.id': 'new',
      'openpath.machine.id': 'machine-1',
    });
    assert.deepEqual(second.fields(), { 'openpath.group.id': 'other' });
  });

  void it('lists tRPC calls in the order they started, with their codes', () => {
    const log = createRequestLog();
    const list = log.startTrpcCall('requests.list');
    const approve = log.startTrpcCall('requests.approve');
    const stats = log.startTrpcCall('requests.stats');

    stats('OK');
    approve('NOT_FOUND', 'request_not_found');
    list('OK');

    assert.deepEqual(log.fields(), {
      'trpc.procedures': 'requests.list,requests.approve,requests.stats',
      'trpc.result_codes': 'OK,NOT_FOUND,OK',
      'openpath.result.reason': 'request_not_found',
    });
  });

  void it('joins distinct reasons in procedure order and marks unfinished calls', () => {
    const log = createRequestLog();
    annotateRequestLog({ 'openpath.result.reason': 'ignored_outside' });
    log.annotate({ 'openpath.result.reason': 'annotated' });
    const first = log.startTrpcCall('a');
    const second = log.startTrpcCall('b');
    const third = log.startTrpcCall('c');
    log.startTrpcCall('d');
    third('CONFLICT', 'second_reason');
    second('FORBIDDEN', 'first_reason');
    first('FORBIDDEN', 'first_reason');

    assert.equal(log.fields()['openpath.result.reason'], 'first_reason,second_reason');
    assert.equal(
      log.fields()['trpc.result_codes'],
      'FORBIDDEN,FORBIDDEN,CONFLICT,CLIENT_CLOSED_REQUEST'
    );
  });
});

void describe('reason carried by an error', () => {
  void it('leaves the message, cause and JSON shape alone', () => {
    const cause = new Error('cause');
    const error = new Error('No such request', { cause });
    const before = { json: JSON.stringify(error), keys: Object.keys(error) };

    const tagged = withReason(error, 'request_not_found');

    assert.equal(tagged, error);
    assert.equal(readReason(tagged), 'request_not_found');
    assert.equal(tagged.message, 'No such request');
    assert.equal(tagged.cause, cause);
    assert.deepEqual({ json: JSON.stringify(tagged), keys: Object.keys(tagged) }, before);
  });

  void it('reads nothing from untagged values', () => {
    assert.equal(readReason(new Error('x')), undefined);
    assert.equal(readReason(null), undefined);
    assert.equal(readReason('x'), undefined);
  });
});

void describe('describeErrorOrigin', () => {
  const root = '/srv/app';

  void it('names the first frame of our own code', () => {
    const error = errorWithStack(
      new TypeError('boom'),
      'emit (node:events:518:28)',
      'run (file:///srv/app/node_modules/express/lib/router.js:5:3)',
      'async loadThing (file:///srv/app/api/dist/src/services/x.js:12:7)',
      'other (/srv/app/api/dist/src/services/y.js:1:1)'
    );

    assert.deepEqual(describeErrorOrigin(error, root), {
      'error.type': 'TypeError',
      'code.file.path': 'api/dist/src/services/x.js',
      'code.line.number': 12,
      'code.function.name': 'loadThing',
    });
  });

  void it('reads the PostgreSQL code and the frame through wrapping errors', () => {
    class DatabaseError extends Error {
      readonly severity = 'ERROR';
      readonly code = '23505';
    }
    class DrizzleQueryError extends Error {}
    const driver = errorWithStack(
      new DatabaseError('duplicate key'),
      'parse (/srv/app/node_modules/pg-protocol/dist/parser.js:1:1)'
    );
    const wrapped = errorWithStack(
      new DrizzleQueryError('Failed query', { cause: driver }),
      '/srv/app/api/src/lib/storage.ts:40:2'
    );
    const outer = new Error('Internal', { cause: wrapped });
    outer.name = 'TRPCError';
    errorWithStack(outer, 'call (/srv/app/node_modules/@trpc/server/dist/x.js:1:1)');

    assert.deepEqual(describeErrorOrigin(outer, root), {
      'error.type': 'DrizzleQueryError',
      'db.response.status_code': '23505',
      'code.file.path': 'api/src/lib/storage.ts',
      'code.line.number': 40,
    });
  });

  void it('prefers the system code as the error type', () => {
    const socket = Object.assign(new Error('connect refused'), { code: 'ECONNREFUSED' });
    const error = new Error('Failed query', { cause: socket });

    assert.equal(describeErrorOrigin(error, root)['error.type'], 'ECONNREFUSED');
    assert.equal(describeErrorOrigin(socket, root)['db.response.status_code'], undefined);
  });

  void it('does not take a frame out of the error message', () => {
    const error = errorWithStack(
      new Error('x\n    at fake (/srv/app/secret value:1:1)'),
      'real (/srv/app/api/src/a.ts:3:4)'
    );

    assert.equal(describeErrorOrigin(error, root)['code.function.name'], 'real');
  });

  void it('skips a frame whose file URL cannot be read', () => {
    const error = errorWithStack(
      new Error('boom'),
      'bad (file://elsewhere/srv/app/x.js:1:1)',
      'real (file:///srv/app/api/src/a.ts:3:4)'
    );

    assert.equal(describeErrorOrigin(error, root)['code.function.name'], 'real');
  });

  void it('survives a cause loop and values that are not errors', () => {
    const error = new Error('loop');
    error.cause = error;

    assert.equal(describeErrorOrigin(error, root)['error.type'], 'Error');
    assert.deepEqual(describeErrorOrigin('text', root), { 'error.type': 'NonError' });
  });

  void it('locates a really thrown error', () => {
    const origin = describeErrorOrigin(new Error('here'), resolve(import.meta.dirname, '..'));

    assert.equal(origin['code.file.path'], 'tests/request-log.test.ts');
  });
});

void describe('scrubLogText', () => {
  void it('removes tokens from URLs', () => {
    assert.equal(
      scrubLogText('GET /w/abc123/whitelist.txt?token=t0k&keep=1&input=%7B%22a%22%7D'),
      'GET /w/[REDACTED]/whitelist.txt?token=[REDACTED]&keep=1&input=[REDACTED]'
    );
  });

  void it('leaves the machine token route pattern readable', () => {
    assert.equal(scrubLogText('/w/:machineToken/whitelist.txt'), '/w/:machineToken/whitelist.txt');
    assert.equal(scrubLogText('/w/:machineTokenX/whitelist.txt'), '/w/[REDACTED]/whitelist.txt');
  });

  void it('removes email addresses but not package versions', () => {
    assert.equal(
      scrubLogText('user maría.p+1@school.example.org and a%40b.es (ana@x.io)'),
      'user [REDACTED] and [REDACTED] ([REDACTED])'
    );
    const specifiers = '@openpath/shared pkg@1.2.3 node_modules/@trpc+server@11.17.0/x.js';
    assert.equal(scrubLogText(specifiers), specifiers);
  });

  void it('removes the values Drizzle prints after a query, keeping the stack', () => {
    const text = [
      'Error: Failed query: select * from "users" where "email" = $1',
      'params: secret name,two',
      'lines,3',
      '    at run (/srv/app/api/src/a.ts:3:4)',
      '    at async main (/srv/app/api/src/b.ts:5:6)',
    ].join('\n');

    assert.equal(
      scrubLogText(text),
      [
        'Error: Failed query: select * from "users" where "email" = $1',
        'params: [REDACTED]',
        '    at run (/srv/app/api/src/a.ts:3:4)',
        '    at async main (/srv/app/api/src/b.ts:5:6)',
      ].join('\n')
    );
  });

  void it('removes the values PostgreSQL quotes', () => {
    assert.equal(
      scrubLogText('Key (name, room)=(Ana (B), 2) already exists.'),
      'Key (name, room)=([REDACTED]) already exists.'
    );
    assert.equal(
      scrubLogText('invalid input syntax for type uuid: "Ana Pérez"'),
      'invalid input syntax for type uuid: "[REDACTED]"'
    );
    assert.equal(
      scrubLogText('Failing row contains (1, Ana, null).'),
      'Failing row contains ([REDACTED]).'
    );
  });

  void it('stays fast on long hostile input', () => {
    const size = 200_000;
    const units = [
      'a',
      'a.',
      'a@',
      '@a.',
      'a%40',
      '\nparams:',
      '\n    at x',
      ')=(',
      'Key (',
      '?token=',
      '/w/',
      'invalid input syntax for type ',
      'Failing row contains (',
    ];
    const inputs = units.map((unit) => unit.repeat(Math.ceil(size / unit.length)));
    inputs.push(`${'a.'.repeat(size / 2)}@`, `@${'a.'.repeat(size / 2)}1`);

    const startedAt = performance.now();
    for (const input of inputs) {
      scrubLogText(input);
    }

    assert.ok(performance.now() - startedAt < 1000);
  });
});

void describe('scrubLogValue', () => {
  void it('scrubs every nested string and leaves the given value alone', () => {
    const given = { list: ['person@school.example', 1], safe: { a: null } };

    assert.deepEqual(scrubLogValue(given), { list: ['[REDACTED]', 1], safe: { a: null } });
    assert.equal(given.list[0], 'person@school.example');
    assert.equal(scrubLogValue(given.safe), given.safe);
  });

  void it('reduces an error to its text, code and cause', () => {
    const cause = Object.assign(new Error('Key (email)=(ana@school.example) already exists.'), {
      code: '23505',
      detail: 'secret detail',
    });
    const failure = Object.assign(new Error('Failed query', { cause }), { params: ['secret'] });

    const text = JSON.stringify(scrubLogValue({ failure }));

    assert.match(text, /Failed query/);
    assert.match(text, /"code":"23505"/);
    assert.doesNotMatch(text, /secret|ana@/);
  });

  void it('returns something printable for circular, deep, binary, big and unreadable values', () => {
    const circular: Record<string, unknown> = {};
    circular.self = circular;
    let deep: unknown = 'end';
    for (let level = 0; level < 20; level += 1) deep = { deep };
    const unreadable = {
      get broken(): string {
        throw new Error('no');
      },
    };

    const text = JSON.stringify(
      scrubLogValue({ circular, deep, bytes: Buffer.from('secret'), big: 10n, unreadable })
    );

    assert.match(text, /\[Circular\].*\[Truncated\].*\[Binary\].*"big":"10".*\[Unreadable\]/);
  });
});
