// Runs the real logger as a production service does, with `logs/` under the current folder.
import { once } from 'node:events';
import type { AddressInfo } from 'node:net';
import { setTimeout as pause } from 'node:timers/promises';

process.env.NODE_ENV = 'production';

const { default: express } = await import('express');
const { logger } = await import('../../src/lib/logger.js');

const app = express();
app.use(logger.requestMiddleware);
app.get('/ping', (_req, res) => {
  res.send('pong');
});
const server = app.listen(0, '127.0.0.1');
await once(server, 'listening');
const url = `http://127.0.0.1:${String((server.address() as AddressInfo).port)}/ping`;
const ping = async (): Promise<string> => (await fetch(url)).text();

await ping();
await pause(100);
for (let line = 0; line < Number(process.env.LOG_BULK_LINES ?? 0); line += 1) {
  logger.info('bulk', { data: 'x '.repeat(50_000) });
  await pause(5);
}
await pause(100);
process.stdout.write(`ANSWERED ${await ping()}\n`);
await pause(100);
server.close();
