import { describe, expect, it } from 'vitest';
import { toQuerySourceState } from '../query-source-state';

describe('toQuerySourceState', () => {
  it('reports a source that has not answered yet', () => {
    expect(toQuerySourceState({ status: 'pending', isFetched: false, dataUpdatedAt: 0 })).toEqual({
      settled: false,
      failed: false,
      updatedAt: null,
    });
  });

  it('stays settled while it is refetching data it already has', () => {
    expect(toQuerySourceState({ status: 'success', isFetched: true, dataUpdatedAt: 1234 })).toEqual(
      { settled: true, failed: false, updatedAt: 1234 }
    );
  });

  it('reports a failed source without data as settled and failed', () => {
    expect(toQuerySourceState({ status: 'error', isFetched: true, dataUpdatedAt: 0 })).toEqual({
      settled: true,
      failed: true,
      updatedAt: null,
    });
  });

  it('keeps the data time when a refetch fails', () => {
    expect(toQuerySourceState({ status: 'error', isFetched: true, dataUpdatedAt: 1234 })).toEqual({
      settled: true,
      failed: true,
      updatedAt: 1234,
    });
  });

  it('stays failed while a source without data retries', () => {
    expect(toQuerySourceState({ status: 'pending', isFetched: true, dataUpdatedAt: 0 })).toEqual({
      settled: true,
      failed: true,
      updatedAt: null,
    });
  });
});
