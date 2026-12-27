import { setTimeout as delay } from 'node:timers/promises';
import { stripVTControlCharacters } from 'node:util';

/** Everything the console transport wrote while `run` was running. */
export async function captureLogLines(run: () => unknown): Promise<string> {
  const originalWrite = process.stdout.write.bind(process.stdout);
  let output = '';
  process.stdout.write = ((chunk: string | Uint8Array, ...rest: never[]) => {
    // The logger writes strings; the test runner reports to its parent in binary.
    if (typeof chunk !== 'string') return originalWrite(chunk, ...rest);
    output += chunk;
    return true;
  }) as typeof process.stdout.write;

  try {
    await run();
    return stripVTControlCharacters(output);
  } finally {
    process.stdout.write = originalWrite;
  }
}

export type LogLine = Record<string, unknown> & { level: string };

/** The captured lines with this message, as fields. */
export function linesOf(output: string, message: string): LogLine[] {
  const pattern = /^\S+ \S+ (\w+): (?:\[([^\]]*)\])? (.*?) (\{.*\})$/;
  return output.split('\n').flatMap((line) => {
    const match = pattern.exec(line);
    if (match?.[3] !== message) return [];
    const [, level = '', requestId, , fields = '{}'] = match;
    return [{ level, requestId, ...(JSON.parse(fields) as Record<string, unknown>) }];
  });
}

/** Runs the requests and returns the request lines they produced. */
export async function requestLines(run: () => Promise<unknown>): Promise<LogLine[]> {
  const output = await captureLogLines(async () => {
    await run();
    // The line is written when the server finishes the response, which can be
    // after the client has read it.
    await delay(50);
  });
  return linesOf(output, 'HTTP request completed');
}
