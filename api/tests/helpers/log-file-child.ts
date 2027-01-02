// Runs the real logger as a production service does, with `logs/` under the current folder.
import { once } from 'node:events';
import type { AddressInfo } from 'node:net';
import { mock } from 'node:test';
import { setTimeout as pause } from 'node:timers/promises';

process.env.NODE_ENV = 'production';

const scenario = process.env.LOG_SCENARIO ?? 'default';
const clockStart = process.env.LOG_CLOCK_START ? Number(process.env.LOG_CLOCK_START) : undefined;
if (clockStart !== undefined) {
  mock.timers.enable({ apis: ['Date', 'setInterval'], now: clockStart });
}
const advanceDayTo = (timestamp: number): void => {
  mock.timers.setTime(timestamp);
  mock.timers.tick(60_000);
};
if (scenario === 'flush-stuck') {
  const { default: winston } = await import('winston');
  const { appendFileSync } = await import('node:fs');
  const firstDay = new Date(clockStart ?? Date.now()).toISOString().slice(0, 10);
  const secondDay = new Date(Number(process.env.LOG_SECOND_DAY_START)).toISOString().slice(0, 10);
  const filePrototype = winston.transports.File.prototype as unknown as {
    end: (...args: unknown[]) => unknown;
  };
  const originalEnd = filePrototype.end;
  filePrototype.end = function (this: { filename?: string }, ...args: unknown[]): unknown {
    const name = this.filename ?? '';
    if (name.includes(`combined-${firstDay}`)) return undefined;
    if (name.includes(`combined-${secondDay}`)) appendFileSync('ended-day2', '1');
    return originalEnd.apply(this, args);
  };
}
const { default: express } = await import('express');
const { logger } = await import('../../src/lib/logger.js');

if (scenario === 'disk-full-burst' || scenario === 'disk-full-burst-day-change') {
  await pause(300);
  const data = 'x '.repeat(50_000);
  for (let index = 0; index < 400; index += 1) {
    logger.info('burst', { index, data });
  }
  if (scenario === 'disk-full-burst-day-change') {
    advanceDayTo(Number(process.env.LOG_SECOND_DAY_START));
    for (let index = 0; index < 5; index += 1) {
      logger.info('recovered', { index });
    }
  }
  await pause(300);
}

if (scenario === 'day-change-timer') {
  const total = Number(process.env.LOG_DAY_CHANGE_LINES ?? '100');
  const secondDay = Number(process.env.LOG_SECOND_DAY_START);
  for (let index = 0; index < total; index += 1) {
    if (index === Math.floor(total / 2)) advanceDayTo(secondDay);
    logger.info('day-line', { index });
    await pause(5);
  }
  await pause(100);
}

const app = express();
app.use(logger.requestMiddleware);
app.get('/ping', (_req, res) => {
  res.send('pong');
});
const server = app.listen(0, '127.0.0.1');
await once(server, 'listening');
const url = `http://127.0.0.1:${String((server.address() as AddressInfo).port)}/ping`;
const ping = async (): Promise<string> => (await fetch(url)).text();

if (
  scenario !== 'day-change-timer' &&
  scenario !== 'disk-full-burst' &&
  scenario !== 'disk-full-burst-day-change'
)
  await ping();
await pause(100);

if (scenario === 'day-change-manual') {
  const total = Number(process.env.LOG_DAY_CHANGE_LINES ?? '40');
  const secondDay = Number(process.env.LOG_SECOND_DAY_START);
  for (let index = 0; index < total; index += 1) {
    if (index === Math.floor(total / 2)) advanceDayTo(secondDay);
    logger.info('day-line', { index });
  }
} else if (scenario === 'fail-recover') {
  for (let line = 0; line < Number(process.env.LOG_BULK_LINES ?? 30); line += 1) {
    logger.info('bulk', { data: 'x '.repeat(50_000) });
    await pause(5);
  }
  advanceDayTo(Number(process.env.LOG_SECOND_DAY_START));
  for (let index = 0; index < 5; index += 1) {
    logger.info('recovered', { index });
  }
} else if (scenario === 'rotation-change') {
  const first = Number(process.env.LOG_ROTATION_FIRST ?? '120');
  const second = Number(process.env.LOG_ROTATION_SECOND ?? '30');
  const data = 'x '.repeat(50_000);
  logger.info('rotation-line', { index: 0, data: 'x'.repeat(10 * 1024 * 1024 + 1_000) });
  for (let index = 1; index < first; index += 1) {
    logger.info('rotation-line', { index, data });
  }
  advanceDayTo(Number(process.env.LOG_SECOND_DAY_START));
  for (let index = first; index < first + second; index += 1) {
    logger.info('rotation-line', { index, data });
  }
} else if (scenario === 'flush-stuck') {
  for (let index = 0; index < 10; index += 1) {
    logger.info('yesterday-line', { index, data: 'x '.repeat(200) });
  }
  advanceDayTo(Number(process.env.LOG_SECOND_DAY_START));
  const total = Number(process.env.LOG_FLUSH_LINES ?? '60');
  for (let index = 0; index < total; index += 1) {
    logger.info('today-line', { index, data: 'x '.repeat(200) });
  }
} else if (scenario === 'flush') {
  const total = Number(process.env.LOG_FLUSH_LINES ?? '200');
  for (let index = 0; index < total; index += 1) {
    logger.info('flush-line', { index, data: 'x '.repeat(200) });
  }
  advanceDayTo(Number(process.env.LOG_SECOND_DAY_START));
  logger.info('flush-line', { index: total, data: 'x '.repeat(200) });
} else if (scenario === 'default') {
  for (let line = 0; line < Number(process.env.LOG_BULK_LINES ?? 0); line += 1) {
    logger.info('bulk', { data: 'x '.repeat(50_000) });
    await pause(5);
  }
}

process.stdout.write(`ANSWERED ${await ping()}\n`);
await pause(100);
if (scenario === 'flush' || scenario === 'flush-stuck') {
  const flush = (logger as { flush?: () => Promise<void> }).flush;
  if (flush) await flush();
  process.exit(0);
}
server.close();
