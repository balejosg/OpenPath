export interface QuerySourceLike {
  status: 'pending' | 'error' | 'success';
  isFetched: boolean;
  dataUpdatedAt: number;
}

export interface QuerySourceState {
  settled: boolean;
  failed: boolean;
  updatedAt: number | null;
}

export function toQuerySourceState(query: QuerySourceLike): QuerySourceState {
  return {
    settled: query.isFetched,
    failed: query.status === 'error' || (query.status === 'pending' && query.isFetched),
    updatedAt: query.dataUpdatedAt > 0 ? query.dataUpdatedAt : null,
  };
}
