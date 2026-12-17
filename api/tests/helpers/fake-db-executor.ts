import type { DbExecutor } from '../../src/db/index.js';

export type FakeResponse = unknown[] | Error;

export interface FakeTraceEntry {
  kind: string;
  table?: unknown;
  values?: unknown;
  where?: unknown[];
  set?: unknown;
  onConflictDoNothing?: boolean;
  returning?: boolean;
}

export class FakeExecutor {
  public readonly responses: FakeResponse[];
  public readonly trace: FakeTraceEntry[] = [];
  public readonly operations: { kind: string; values?: unknown }[] = [];

  public constructor(responses: FakeResponse[]) {
    this.responses = responses;
  }

  public select(_fields?: unknown): FakeQuery {
    return new FakeQuery(this, 'select');
  }

  public insert(table: unknown): FakeQuery {
    return new FakeQuery(this, 'insert', table);
  }

  public update(table: unknown): FakeQuery {
    return new FakeQuery(this, 'update', table);
  }

  public delete(table: unknown): FakeQuery {
    return new FakeQuery(this, 'delete', table);
  }

  public execute(): Promise<unknown> {
    return Promise.resolve([]);
  }

  public next(kind: string): unknown[] {
    const response = this.responses.shift();
    if (response === undefined) {
      throw new Error(`No fake response queued for ${kind}`);
    }
    if (response instanceof Error) {
      throw response;
    }
    return response;
  }
}

export class FakeQuery implements PromiseLike<unknown[]> {
  private readonly executor: FakeExecutor;
  private readonly kind: string;
  private readonly entry: FakeTraceEntry;

  public constructor(executor: FakeExecutor, kind: string, table?: unknown) {
    this.executor = executor;
    this.kind = kind;
    this.entry = { kind, table };
    this.executor.trace.push(this.entry);
  }

  public from(): this {
    return this;
  }

  public where(...args: unknown[]): this {
    this.entry.where = args;
    return this;
  }

  public limit(): this {
    return this;
  }

  public orderBy(): this {
    return this;
  }

  public values(values: unknown): this {
    this.entry.values = values;
    this.executor.operations.push({ kind: 'insert-values', values });
    return this;
  }

  public onConflictDoNothing(): this {
    this.entry.onConflictDoNothing = true;
    return this;
  }

  public set(values: unknown): this {
    this.entry.set = values;
    this.executor.operations.push({ kind: 'update-set', values });
    return this;
  }

  public returning(): this {
    this.entry.returning = true;
    return this;
  }

  public then<TResult1 = unknown[], TResult2 = never>(
    onfulfilled?: ((value: unknown[]) => TResult1 | PromiseLike<TResult1>) | null,
    onrejected?: ((reason: unknown) => TResult2 | PromiseLike<TResult2>) | null
  ): Promise<TResult1 | TResult2> {
    return Promise.resolve()
      .then(() => this.executor.next(this.kind))
      .then(onfulfilled, onrejected);
  }
}

export function fakeExecutor(responses: FakeResponse[]): {
  executor: DbExecutor;
  fake: FakeExecutor;
} {
  const fake = new FakeExecutor(responses);
  return { executor: fake as unknown as DbExecutor, fake };
}
