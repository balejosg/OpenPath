import type { DbExecutor } from '../../src/executor.js';

export type FakeResponse = unknown[] | Error;

export interface FakeTraceEntry {
  kind: string;
  table?: unknown;
  fields?: unknown;
  values?: unknown;
  where?: unknown[];
  orderBy?: unknown[];
  set?: unknown;
  onConflictDoNothing?: boolean;
  onConflictDoUpdate?: unknown;
  returning?: boolean;
  lockStrength?: unknown;
}

export class FakeExecutor {
  public readonly responses: FakeResponse[];
  public readonly operations: Array<{ kind: string; values?: unknown }> = [];
  public readonly trace: FakeTraceEntry[] = [];

  public constructor(responses: FakeResponse[]) {
    this.responses = responses;
  }

  public select(fields?: unknown): FakeQuery {
    return new FakeQuery(this, 'select', { fields });
  }

  public insert(table: unknown): FakeQuery {
    return new FakeQuery(this, 'insert', { table });
  }

  public update(table: unknown): FakeQuery {
    return new FakeQuery(this, 'update', { table });
  }

  public delete(table: unknown): FakeQuery {
    return new FakeQuery(this, 'delete', { table });
  }

  public execute(): Promise<unknown> {
    return Promise.resolve([]);
  }

  public transaction<T>(operation: (executor: FakeExecutor) => Promise<T>): Promise<T> {
    return operation(this);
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

  public constructor(executor: FakeExecutor, kind: string, details: Partial<FakeTraceEntry>) {
    this.executor = executor;
    this.kind = kind;
    this.entry = { kind, ...details };
    this.executor.trace.push(this.entry);
  }

  public from(): this {
    return this;
  }

  public innerJoin(): this {
    return this;
  }

  public where(...args: unknown[]): this {
    this.entry.where = args;
    return this;
  }

  public orderBy(...args: unknown[]): this {
    this.entry.orderBy = args;
    return this;
  }

  public limit(): this {
    return this;
  }

  public for(strength?: unknown): this {
    this.entry.lockStrength = strength;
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

  public onConflictDoUpdate(config: unknown): this {
    this.entry.onConflictDoUpdate = config;
    return this;
  }

  public set(values: unknown): this {
    this.entry.set = values;
    this.executor.operations.push({ kind: 'update-set', values });
    return this;
  }

  public transaction<T>(operation: (executor: FakeExecutor) => Promise<T>): Promise<T> {
    return operation(this.executor);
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
