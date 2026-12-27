import type { Notification, PoolClient } from 'pg';
import { pool } from './pool.js';

export async function sendPgNotification(channel: string, payload: unknown): Promise<void> {
  await pool.query('SELECT pg_notify($1, $2)', [channel, JSON.stringify(payload)]);
}

export async function listenToPgChannel(params: {
  channel: string;
  onNotification: (msg: Notification) => void;
  /** The connection failed or ended; may be called more than once. */
  onLost: (client: PoolClient, error?: Error) => void;
}): Promise<PoolClient> {
  const client = await pool.connect();

  client.on('notification', params.onNotification);
  // Never removed: a late error without a listener would end the process.
  client.on('error', (error) => {
    params.onLost(client, error);
  });
  client.once('end', () => {
    params.onLost(client);
  });

  try {
    await client.query(`LISTEN ${params.channel}`);
  } catch (error) {
    stopListeningToPgChannel(client);
    throw error;
  }
  return client;
}

/** Closes the connection instead of returning it to the pool, which also ends the LISTEN. */
export function stopListeningToPgChannel(client: PoolClient): void {
  client.release(true);
}
