import { describe, it, expect, vi, beforeEach } from 'vitest';
import { waitFor } from '@testing-library/react';
import {
  addRuleWithDetection,
  bulkCreateRulesAction,
  bulkDeleteRulesWithUndoAction,
  deleteRuleWithUndoAction,
  updateRuleAction,
} from '../rules-actions';
import { translateProductText } from '../../i18n/product-i18n';

const t = (
  key: Parameters<typeof translateProductText>[1],
  params?: Parameters<typeof translateProductText>[2]
) => translateProductText('en', key, params);

vi.mock('../trpc', () => ({
  trpc: {
    groups: {
      listRules: {
        query: vi.fn(),
      },
      createRule: {
        mutate: vi.fn(),
      },
      restoreRules: {
        mutate: vi.fn(),
      },
      bulkCreateRules: {
        mutate: vi.fn(),
      },
      bulkDeleteRules: {
        mutate: vi.fn(),
      },
      deleteRule: {
        mutate: vi.fn(),
      },
      updateRule: {
        mutate: vi.fn(),
      },
    },
  },
}));

import { trpc } from '../trpc';

const mockListRules = trpc.groups.listRules.query as unknown as ReturnType<typeof vi.fn>;
const mockCreateRule = trpc.groups.createRule.mutate as unknown as ReturnType<typeof vi.fn>;
const mockRestoreRules = trpc.groups.restoreRules.mutate as unknown as ReturnType<typeof vi.fn>;
const mockBulkCreateRules = trpc.groups.bulkCreateRules.mutate as unknown as ReturnType<
  typeof vi.fn
>;
const mockBulkDeleteRules = trpc.groups.bulkDeleteRules.mutate as unknown as ReturnType<
  typeof vi.fn
>;
const mockDeleteRule = trpc.groups.deleteRule.mutate as unknown as ReturnType<typeof vi.fn>;
const mockUpdateRule = trpc.groups.updateRule.mutate as unknown as ReturnType<typeof vi.fn>;

const temporaryRule = {
  groupId: 'g1',
  type: 'whitelist',
  value: 'example.com',
  enabled: false,
  comment: null,
  expiresAt: '2026-12-26T12:00:00.000Z',
  boundClassroomId: 'classroom-1',
  boundGroupSource: 'schedule',
  restoreDisabled: true,
};

describe('rules-actions', () => {
  type OnToastFn = (message: string, type: 'success' | 'error', undoAction?: () => void) => void;

  const onToast = vi.fn<OnToastFn>();
  const fetchRules = vi.fn().mockResolvedValue(undefined);
  const fetchCounts = vi.fn().mockResolvedValue(undefined);

  const params = {
    groupId: 'g1',
    onToast,
    fetchRules,
    fetchCounts,
    t,
    locale: 'en' as const,
  };

  beforeEach(() => {
    vi.clearAllMocks();
    mockListRules.mockResolvedValue([]);
  });

  it('returns false for empty/whitespace input', async () => {
    await expect(addRuleWithDetection('   ', params)).resolves.toBe(false);
    expect(mockListRules).not.toHaveBeenCalled();
    expect(mockCreateRule).not.toHaveBeenCalled();
  });

  it('toasts duplicate when API returns created:false', async () => {
    mockCreateRule.mockResolvedValue({ created: false });

    await expect(addRuleWithDetection('example.com', params)).resolves.toBe(false);
    expect(onToast).toHaveBeenCalledWith('"example.com" already exists as Allowed', 'error');
    expect(fetchRules).not.toHaveBeenCalled();
    expect(fetchCounts).not.toHaveBeenCalled();
  });

  it('toasts duplicate when API throws conflict-like error', async () => {
    mockCreateRule.mockRejectedValue({ data: { code: 'CONFLICT' } });

    await expect(addRuleWithDetection('example.com', params)).resolves.toBe(false);
    expect(onToast).toHaveBeenCalledWith('"example.com" already exists as Allowed', 'error');
  });

  it('toasts success and refetches on success', async () => {
    mockCreateRule.mockResolvedValue({ id: 'r1' });

    await expect(addRuleWithDetection('example.com', params)).resolves.toBe(true);
    expect(onToast).toHaveBeenCalledWith('"example.com" added as Allowed', 'success');
    expect(fetchRules).toHaveBeenCalledTimes(1);
    expect(fetchCounts).toHaveBeenCalledTimes(1);
  });

  it('uses explicit ruleType without re-running legacy auto-detection', async () => {
    mockCreateRule.mockResolvedValue({ id: 'r2' });

    await expect(
      addRuleWithDetection('https://es.wikipedia.org/wiki/Fotosintesis', {
        ...params,
        ruleType: 'allowed_path',
      })
    ).resolves.toBe(true);

    expect(mockListRules).not.toHaveBeenCalled();
    expect(mockCreateRule).toHaveBeenCalledWith({
      groupId: 'g1',
      type: 'allowed_path',
      value: 'es.wikipedia.org/wiki/fotosintesis',
    });
    expect(onToast).toHaveBeenCalledWith(
      '"es.wikipedia.org/wiki/fotosintesis" added as Allowed path',
      'success'
    );
  });

  it('bulkCreateRulesAction: toasts success and refetches', async () => {
    mockBulkCreateRules.mockResolvedValue({ count: 2 });

    await expect(
      bulkCreateRulesAction(['a.com', 'b.com'], 'whitelist', {
        groupId: 'g1',
        onToast,
        fetchRules,
        fetchCounts,
        t,
        locale: 'en' as const,
      })
    ).resolves.toEqual({ created: 2, total: 2 });

    expect(onToast).toHaveBeenCalledWith('2 rules imported', 'success');
    expect(fetchRules).toHaveBeenCalled();
    expect(fetchCounts).toHaveBeenCalled();
  });

  it('bulkCreateRulesAction: toasts when everything is duplicate', async () => {
    mockBulkCreateRules.mockResolvedValue({ count: 0 });

    await expect(
      bulkCreateRulesAction(['a.com'], 'whitelist', {
        groupId: 'g1',
        onToast,
        fetchRules,
        fetchCounts,
        t,
        locale: 'en' as const,
      })
    ).resolves.toEqual({ created: 0, total: 1 });

    expect(onToast).toHaveBeenCalledWith('All rules already exist', 'error');
    expect(fetchRules).not.toHaveBeenCalled();
    expect(fetchCounts).not.toHaveBeenCalled();
  });

  it('updateRuleAction: toasts success and refetches', async () => {
    mockUpdateRule.mockResolvedValue({ id: 'r1' });

    await expect(
      updateRuleAction(
        'r1',
        { value: 'example.com' },
        { groupId: 'g1', onToast, fetchRules, t, locale: 'en' as const }
      )
    ).resolves.toBe(true);

    expect(onToast).toHaveBeenCalledWith('Rule updated', 'success');
    expect(fetchRules).toHaveBeenCalledTimes(1);
  });

  it('updateRuleAction: toasts error on failure', async () => {
    mockUpdateRule.mockRejectedValue(new Error('backend failure'));

    await expect(
      updateRuleAction(
        'r1',
        { value: 'example.com' },
        { groupId: 'g1', onToast, fetchRules, t, locale: 'en' as const }
      )
    ).resolves.toBe(false);

    expect(onToast).toHaveBeenCalledWith('Unable to update rule', 'error');
    expect(fetchRules).not.toHaveBeenCalled();
  });

  it('deleteRuleWithUndoAction: deletes and exposes undo action', async () => {
    const undoData = [temporaryRule];
    mockDeleteRule.mockResolvedValue({ deleted: true, undo: undoData });
    mockRestoreRules.mockResolvedValue({ restored: 1 });

    await deleteRuleWithUndoAction(
      {
        id: 'r1',
        groupId: 'g1',
        type: 'whitelist',
        value: 'example.com',
        comment: null,
      },
      { onToast, fetchRules, fetchCounts, t, locale: 'en' as const }
    );

    expect(mockDeleteRule).toHaveBeenCalledWith({ id: 'r1', groupId: 'g1' });
    expect(fetchRules).toHaveBeenCalledTimes(1);
    expect(fetchCounts).toHaveBeenCalledTimes(1);

    const undo = onToast.mock.calls.find((call) => call[0] === '"example.com" deleted')?.[2];
    expect(typeof undo).toBe('function');

    (undo as () => void)();

    await waitFor(() => {
      expect(mockRestoreRules).toHaveBeenCalledWith({ rules: undoData });
    });

    await waitFor(() => {
      expect(onToast).toHaveBeenCalledWith('"example.com" restored', 'success');
    });
    expect(mockCreateRule).not.toHaveBeenCalled();
  });

  it('deleteRuleWithUndoAction: says so when nothing was put back', async () => {
    mockDeleteRule.mockResolvedValue({ deleted: true, undo: [temporaryRule] });
    mockRestoreRules.mockResolvedValue({ restored: 0 });

    await deleteRuleWithUndoAction(
      { id: 'r1', groupId: 'g1', type: 'whitelist', value: 'example.com', comment: null },
      { onToast, fetchRules, fetchCounts, t, locale: 'en' as const }
    );
    onToast.mock.calls[0]?.[2]?.();

    await waitFor(() => {
      expect(onToast).toHaveBeenCalledWith('Unable to restore rule', 'error');
    });
  });

  it('deleteRuleWithUndoAction: offers no undo when the rule was already gone', async () => {
    mockDeleteRule.mockResolvedValue({ deleted: false, undo: [] });

    await deleteRuleWithUndoAction(
      { id: 'r1', groupId: 'g1', type: 'whitelist', value: 'example.com', comment: null },
      { onToast, fetchRules, fetchCounts, t, locale: 'en' as const }
    );

    expect(onToast).toHaveBeenCalledWith('"example.com" deleted', 'success', undefined);
  });

  it('bulkDeleteRulesWithUndoAction: clears selection, toasts, and supports undo', async () => {
    const undoData = [temporaryRule, { ...temporaryRule, value: 'b.com' }];
    mockBulkDeleteRules.mockResolvedValue({ deleted: 2, rules: [], undo: undoData });
    mockRestoreRules.mockResolvedValue({ restored: 2 });

    const clearSelection = vi.fn();

    await bulkDeleteRulesWithUndoAction({
      ids: ['r1', 'r2'],
      clearSelection,
      onToast,
      fetchRules,
      fetchCounts,
      t,
      locale: 'en' as const,
    });

    expect(clearSelection).toHaveBeenCalledTimes(1);
    expect(fetchRules).toHaveBeenCalledTimes(1);
    expect(fetchCounts).toHaveBeenCalledTimes(1);

    const undo = onToast.mock.calls.find((call) => call[0] === '2 rules deleted')?.[2];
    expect(typeof undo).toBe('function');

    (undo as () => void)();

    await waitFor(() => {
      expect(mockRestoreRules).toHaveBeenCalledExactlyOnceWith({ rules: undoData });
    });

    await waitFor(() => {
      expect(onToast).toHaveBeenCalledWith('2 rules restored', 'success');
    });
  });
});
