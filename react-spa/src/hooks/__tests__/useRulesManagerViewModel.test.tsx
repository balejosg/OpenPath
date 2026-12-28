import { act, renderHook, waitFor } from '@testing-library/react';
import type { DragEvent } from 'react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { OpenPathI18nProvider, PRODUCT_LOCALE_STORAGE_KEY } from '../../i18n/product-i18n';
import { useRulesManagerViewModel } from '../useRulesManagerViewModel';

const flatRefetch = vi.fn().mockResolvedValue(undefined);
const groupedRefetch = vi.fn().mockResolvedValue(undefined);
const addRule = vi.fn().mockResolvedValue(true);
const listState = vi.hoisted(() => ({ filter: 'all', search: '' }));
const readMultipleFilesMock = vi.hoisted(() => vi.fn());

vi.mock('../../lib/fileReader', () => ({ readMultipleFiles: readMultipleFilesMock }));

vi.mock('../useRulesManager', () => ({
  useRulesManager: () => ({
    rules: [],
    total: 0,
    loading: false,
    error: null,
    page: 1,
    setPage: vi.fn(),
    totalPages: 1,
    filter: listState.filter,
    setFilter: vi.fn(),
    search: listState.search,
    setSearch: vi.fn(),
    counts: { all: 0, allowed: 0, blocked: 0, disabled: 0 },
    selectedIds: new Set<string>(),
    toggleSelection: vi.fn(),
    toggleSelectAll: vi.fn(),
    clearSelection: vi.fn(),
    isAllSelected: false,
    hasSelection: false,
    addRule,
    deleteRule: vi.fn(),
    bulkDeleteRules: vi.fn(),
    bulkCreateRules: vi.fn(),
    updateRule: vi.fn(),
    refetch: flatRefetch,
  }),
}));

vi.mock('../useGroupedRulesManager', () => ({
  useGroupedRulesManager: () => ({
    domainGroups: [],
    totalRules: 0,
    loading: false,
    error: null,
    page: 1,
    setPage: vi.fn(),
    totalPages: 1,
    filter: 'all',
    setFilter: vi.fn(),
    search: '',
    setSearch: vi.fn(),
    counts: { all: 0, allowed: 0, blocked: 0, disabled: 0 },
    selectedIds: new Set<string>(),
    toggleSelection: vi.fn(),
    toggleSelectAll: vi.fn(),
    clearSelection: vi.fn(),
    isAllSelected: false,
    hasSelection: false,
    addRule: vi.fn(),
    deleteRule: vi.fn(),
    bulkDeleteRules: vi.fn(),
    bulkCreateRules: vi.fn(),
    updateRule: vi.fn(),
    refetch: groupedRefetch,
  }),
}));

const detectRuleTypeForIntentMock = vi.hoisted(() =>
  vi.fn((_value: string, _intent?: string, _domains?: string[], _locale?: string) => ({
    type: 'whitelist' as const,
    cleanedValue: _value,
    confidence: 'high' as const,
    reason: 'Domain to add to the allowlist',
  }))
);
const validateRuleValueMock = vi.hoisted(() =>
  vi.fn((_value: string, _type: string, _locale?: string): { valid: boolean; error?: string } => ({
    valid: true,
  }))
);

vi.mock('../../lib/ruleDetection', () => ({
  detectRuleTypeForIntent: detectRuleTypeForIntentMock,
  validateRuleValue: validateRuleValueMock,
}));

describe('useRulesManagerViewModel', () => {
  afterEach(() => {
    localStorage.removeItem(PRODUCT_LOCALE_STORAGE_KEY);
  });

  it('adds rules through the active manager and refetches when changing view mode', async () => {
    const { result } = renderHook(() =>
      useRulesManagerViewModel({
        groupId: 'group-1',
        onToast: vi.fn(),
        onError: vi.fn(),
      })
    );

    act(() => {
      result.current.handleInputChange('example.com');
    });

    await act(async () => {
      await result.current.handleAddRule(false);
    });

    act(() => {
      result.current.handleViewModeChange('hierarchical');
    });

    expect(addRule).toHaveBeenCalledWith('example.com', 'whitelist');
    await waitFor(() => {
      expect(groupedRefetch).toHaveBeenCalled();
    });
    expect(result.current.viewMode).toBe('hierarchical');
  });

  it('passes the active intent and locale to live detection and validation', () => {
    detectRuleTypeForIntentMock.mockClear();
    validateRuleValueMock.mockClear();
    validateRuleValueMock.mockReturnValueOnce({
      valid: false,
      error: 'Formato de dominio inválido. Ejemplo válido: example.com',
    });

    const { result } = renderHook(
      () =>
        useRulesManagerViewModel({
          groupId: 'group-1',
          onToast: vi.fn(),
          onError: vi.fn(),
        }),
      {
        wrapper: ({ children }) => (
          <OpenPathI18nProvider locale="es">{children}</OpenPathI18nProvider>
        ),
      }
    );

    act(() => {
      result.current.handleInputChange('goo gle.com');
    });

    expect(detectRuleTypeForIntentMock).toHaveBeenCalledWith('goo gle.com', 'allow', [], 'es');
    expect(validateRuleValueMock).toHaveBeenCalledWith('goo gle.com', 'whitelist', 'es');
    expect(result.current.validationError).toBe(
      'Formato de dominio inválido. Ejemplo válido: example.com'
    );
  });

  it.each([
    ['all', '', 'No hay reglas configuradas. Añade una para empezar.'],
    ['allowed', '', 'No hay reglas permitidas'],
    ['blocked', '', 'No hay reglas bloqueadas'],
    ['disabled', '', 'No hay reglas desactivadas'],
    ['allowed', 'google', 'No hay resultados para tu búsqueda'],
  ])('explains an empty %s list in Spanish (search: "%s")', (filter, search, message) => {
    listState.filter = filter;
    listState.search = search;

    const { result } = renderHook(
      () => useRulesManagerViewModel({ groupId: 'group-1', onToast: vi.fn(), onError: vi.fn() }),
      {
        wrapper: ({ children }) => (
          <OpenPathI18nProvider locale="es">{children}</OpenPathI18nProvider>
        ),
      }
    );

    expect(result.current.emptyMessage).toBe(message);
    listState.filter = 'all';
    listState.search = '';
  });

  it('reports dropped files it cannot read in Spanish', async () => {
    readMultipleFilesMock.mockRejectedValueOnce(new Error('unreadable'));
    const onError = vi.fn();
    const { result } = renderHook(
      () => useRulesManagerViewModel({ groupId: 'group-1', onToast: vi.fn(), onError }),
      {
        wrapper: ({ children }) => (
          <OpenPathI18nProvider locale="es">{children}</OpenPathI18nProvider>
        ),
      }
    );

    act(() => {
      result.current.handleDrop({
        preventDefault: vi.fn(),
        stopPropagation: vi.fn(),
        dataTransfer: { files: [new File(['a'], 'a.txt')] },
      } as unknown as DragEvent);
    });

    await waitFor(() => {
      expect(onError).toHaveBeenCalledWith('No se pudieron leer los archivos');
    });
  });

  it('reports skipped dropped files in Spanish', async () => {
    localStorage.setItem(PRODUCT_LOCALE_STORAGE_KEY, 'es');
    readMultipleFilesMock.mockResolvedValueOnce({
      content: 'google.com',
      skippedFiles: ['photo.jpg', 'doc.pdf'],
    });
    const onError = vi.fn();
    const { result } = renderHook(() =>
      useRulesManagerViewModel({ groupId: 'group-1', onToast: vi.fn(), onError })
    );

    act(() => {
      result.current.handleDrop({
        preventDefault: vi.fn(),
        stopPropagation: vi.fn(),
        dataTransfer: { files: [new File(['a'], 'domains.txt')] },
      } as unknown as DragEvent);
    });

    await waitFor(() => {
      expect(onError).toHaveBeenCalledWith('Archivos ignorados: photo.jpg, doc.pdf');
    });
  });

  it('reports unsupported dropped files in Spanish', async () => {
    localStorage.setItem(PRODUCT_LOCALE_STORAGE_KEY, 'es');
    readMultipleFilesMock.mockResolvedValueOnce({
      content: '',
      skippedFiles: ['image.png'],
    });
    const onError = vi.fn();
    const { result } = renderHook(() =>
      useRulesManagerViewModel({ groupId: 'group-1', onToast: vi.fn(), onError })
    );

    act(() => {
      result.current.handleDrop({
        preventDefault: vi.fn(),
        stopPropagation: vi.fn(),
        dataTransfer: { files: [new File(['a'], 'image.png')] },
      } as unknown as DragEvent);
    });

    await waitFor(() => {
      expect(onError).toHaveBeenCalledWith(
        'Solo se permiten archivos de texto (.txt, .csv, .list)'
      );
    });
  });

  it('shows the Spanish validation error when adding an invalid rule', async () => {
    localStorage.setItem(PRODUCT_LOCALE_STORAGE_KEY, 'es');
    validateRuleValueMock.mockImplementation(() => ({ valid: false }));
    const { result } = renderHook(() =>
      useRulesManagerViewModel({ groupId: 'group-1', onToast: vi.fn(), onError: vi.fn() })
    );

    act(() => {
      result.current.handleInputChange('bad');
    });

    await act(async () => {
      await result.current.handleAddRule(false);
    });

    expect(result.current.inputError).toBe('Formato inválido');
    validateRuleValueMock.mockImplementation(() => ({ valid: true }));
  });
});
