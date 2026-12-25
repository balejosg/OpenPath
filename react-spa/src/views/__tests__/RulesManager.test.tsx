import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, fireEvent, waitFor } from '@testing-library/react';
import { RulesManager } from '../RulesManager';

// Mock the hooks and components
const mockBulkCreateRules = vi.fn().mockResolvedValue({ created: 5, total: 5 });
const mockAddRule = vi.hoisted(() => vi.fn().mockResolvedValue(true));

vi.mock('../../hooks/useRulesManager', () => ({
  useRulesManager: () => ({
    rules: [
      {
        id: '1',
        groupId: 'test-group',
        type: 'whitelist',
        value: 'google.com',
        comment: null,
        createdAt: '2024-01-15T10:00:00Z',
      },
    ],
    total: 1,
    loading: false,
    error: null,
    page: 1,
    setPage: vi.fn(),
    totalPages: 1,
    hasMore: false,
    filter: 'all',
    setFilter: vi.fn(),
    search: '',
    setSearch: vi.fn(),
    counts: { all: 1, allowed: 1, blocked: 0, disabled: 0 },
    // Selection state
    selectedIds: new Set<string>(),
    toggleSelection: vi.fn(),
    toggleSelectAll: vi.fn(),
    clearSelection: vi.fn(),
    isAllSelected: false,
    hasSelection: false,
    // Actions
    addRule: mockAddRule,
    deleteRule: vi.fn(),
    bulkDeleteRules: vi.fn().mockResolvedValue(undefined),
    bulkCreateRules: mockBulkCreateRules,
    updateRule: vi.fn().mockResolvedValue(true),
    refetch: vi.fn(),
  }),
  FilterType: {},
}));

vi.mock('../../hooks/useGroupedRulesManager', () => ({
  useGroupedRulesManager: () => ({
    domainGroups: [
      {
        root: 'google.com',
        rules: [
          {
            id: '1',
            groupId: 'test-group',
            type: 'whitelist',
            value: 'google.com',
            comment: null,
            createdAt: '2024-01-15T10:00:00Z',
          },
        ],
        status: 'allowed',
      },
    ],
    totalGroups: 1,
    totalRules: 1,
    loading: false,
    error: null,
    page: 1,
    setPage: vi.fn(),
    totalPages: 1,
    hasMore: false,
    filter: 'all',
    setFilter: vi.fn(),
    search: '',
    setSearch: vi.fn(),
    counts: { all: 1, allowed: 1, blocked: 0, disabled: 0 },
    selectedIds: new Set<string>(),
    toggleSelection: vi.fn(),
    toggleSelectAll: vi.fn(),
    selectGroup: vi.fn(),
    deselectGroup: vi.fn(),
    clearSelection: vi.fn(),
    isAllSelected: false,
    hasSelection: false,
    addRule: vi.fn().mockResolvedValue(true),
    deleteRule: vi.fn(),
    bulkDeleteRules: vi.fn().mockResolvedValue(undefined),
    bulkCreateRules: mockBulkCreateRules,
    updateRule: vi.fn().mockResolvedValue(true),
    refetch: vi.fn(),
  }),
}));

const mockToastError = vi.fn();
vi.mock('../../components/ui/Toast', () => ({
  useToast: () => ({
    success: vi.fn(),
    error: mockToastError,
    ToastContainer: () => null,
  }),
}));

vi.mock('../../hooks/useGroupSettings', () => ({
  useGroupSettings: () => ({
    metadata: null,
    isOpen: false,
    open: vi.fn(),
    close: vi.fn(),
    saving: false,
    error: null,
    description: '',
    status: 'Active',
    visibility: 'private',
    setDescription: vi.fn(),
    setStatus: vi.fn(),
    setVisibility: vi.fn(),
    save: vi.fn(),
  }),
}));

describe('RulesManager View', () => {
  const defaultProps = {
    groupId: 'test-group',
    groupName: 'Test Group',
    onBack: vi.fn(),
  };

  it('renders view with group name', () => {
    render(<RulesManager {...defaultProps} />);

    expect(screen.getByText('Rules management')).toBeInTheDocument();
    expect(screen.getByText('Test Group')).toBeInTheDocument();
  });

  it('renders back button', () => {
    render(<RulesManager {...defaultProps} />);

    const backButton = screen.getByTitle('Back to groups');
    expect(backButton).toBeInTheDocument();
  });

  it('calls onBack when back button is clicked', () => {
    const handleBack = vi.fn();
    render(<RulesManager {...defaultProps} onBack={handleBack} />);

    fireEvent.click(screen.getByTitle('Back to groups'));
    expect(handleBack).toHaveBeenCalled();
  });

  it('renders search input', () => {
    render(<RulesManager {...defaultProps} />);

    expect(screen.getByPlaceholderText(/search across/i)).toBeInTheDocument();
  });

  it('renders add rule input and button', () => {
    render(<RulesManager {...defaultProps} />);

    expect(screen.getByPlaceholderText(/add domain/i)).toBeInTheDocument();
    expect(screen.getByRole('button', { name: /add/i })).toBeInTheDocument();
  });

  it('renders filter tabs', () => {
    render(<RulesManager {...defaultProps} />);

    expect(screen.getByRole('tab', { name: /^all\s*\d+$/i })).toBeInTheDocument();
    expect(screen.getByRole('tab', { name: /allowed/i })).toBeInTheDocument();
    expect(screen.getByRole('tab', { name: /blocked/i })).toBeInTheDocument();
    expect(screen.getByRole('tab', { name: /disabled/i })).toBeInTheDocument();
  });

  it('renders rules table with data', () => {
    render(<RulesManager {...defaultProps} />);

    expect(screen.getByText('google.com')).toBeInTheDocument();
  });

  it('adds localhost from the rules manager', async () => {
    mockAddRule.mockClear();
    render(<RulesManager {...defaultProps} />);

    fireEvent.change(screen.getByPlaceholderText(/add domain/i), {
      target: { value: 'localhost' },
    });

    expect(screen.getByText(/Will be added as/i)).toBeInTheDocument();
    const addButton = screen.getByRole('button', { name: /add/i });
    expect(addButton).toBeEnabled();
    fireEvent.click(addButton);

    await waitFor(() => {
      expect(mockAddRule).toHaveBeenCalledWith('localhost', 'whitelist');
    });
  });

  it('allows a pasted URL as allowed_path instead of silently blocking it', async () => {
    mockAddRule.mockClear();
    render(<RulesManager {...defaultProps} />);

    fireEvent.change(screen.getByPlaceholderText(/add domain/i), {
      target: { value: 'https://es.wikipedia.org/wiki/Fotosintesis' },
    });

    expect(screen.getByText('Allowed path')).toBeInTheDocument();
    expect(
      screen.getByRole('button', { name: 'Allow all of es.wikipedia.org' })
    ).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: /add/i }));

    await waitFor(() => {
      expect(mockAddRule).toHaveBeenCalledWith(
        'https://es.wikipedia.org/wiki/Fotosintesis',
        'allowed_path'
      );
    });
  });

  it('adds the extracted host as whitelist when clicking Allow all of domain', async () => {
    mockAddRule.mockClear();
    render(<RulesManager {...defaultProps} />);

    fireEvent.change(screen.getByPlaceholderText(/add domain/i), {
      target: { value: 'https://es.wikipedia.org/wiki/Fotosintesis' },
    });

    fireEvent.click(screen.getByRole('button', { name: 'Allow all of es.wikipedia.org' }));

    await waitFor(() => {
      expect(mockAddRule).toHaveBeenCalledWith('es.wikipedia.org', 'whitelist');
    });
  });

  it('warns when a subdomain is already covered in allow mode and supports switching to block', async () => {
    mockAddRule.mockClear();
    render(<RulesManager {...defaultProps} />);

    fireEvent.change(screen.getByPlaceholderText(/add domain/i), {
      target: { value: 'classroom.google.com' },
    });

    expect(
      screen.getByText('"classroom.google.com" is already allowed by "google.com".')
    ).toBeInTheDocument();
    expect(screen.getByRole('button', { name: /add/i })).toBeDisabled();

    fireEvent.click(screen.getByRole('button', { name: 'Block it instead?' }));
    expect(screen.getByText('Blocked subdomain')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: /add/i })).toBeEnabled();

    fireEvent.click(screen.getByRole('button', { name: /add/i }));
    await waitFor(() => {
      expect(mockAddRule).toHaveBeenCalledWith('classroom.google.com', 'blocked_subdomain');
    });
  });
});

// Helper to create mock File objects
function createMockFile(name: string, content: string, type = 'text/plain'): File {
  const blob = new Blob([content], { type });
  return new File([blob], name, { type });
}

// Helper to create a mock DataTransfer object
function createMockDataTransfer(files: File[]): DataTransfer {
  return {
    files: files as unknown as FileList,
    items: files.map((f) => ({
      kind: 'file',
      type: f.type,
      getAsFile: () => f,
    })) as unknown as DataTransferItemList,
    types: ['Files'],
    getData: () => '',
    setData: () => {
      /* noop */
    },
    clearData: () => {
      /* noop */
    },
    setDragImage: () => {
      /* noop */
    },
    dropEffect: 'none',
    effectAllowed: 'all',
  } as unknown as DataTransfer;
}

describe('RulesManager - Page-level Drag and Drop', () => {
  const defaultProps = {
    groupId: 'test-group',
    groupName: 'Test Group',
    onBack: vi.fn(),
  };

  beforeEach(() => {
    vi.clearAllMocks();
  });

  it('shows drag overlay when dragging file over page', () => {
    render(<RulesManager {...defaultProps} />);

    const container = screen.getByText('Rules management').closest('div[class*="space-y-6"]');
    if (!container) throw new Error('Container not found');

    const file = createMockFile('domains.txt', 'google.com');
    const dataTransfer = createMockDataTransfer([file]);

    fireEvent.dragEnter(container, { dataTransfer });

    expect(screen.getByTestId('page-drag-overlay')).toBeInTheDocument();
    expect(screen.getByText('Drop files here')).toBeInTheDocument();
  });

  it('hides drag overlay when drag leaves', () => {
    render(<RulesManager {...defaultProps} />);

    const container = screen.getByText('Rules management').closest('div[class*="space-y-6"]');
    if (!container) throw new Error('Container not found');

    const file = createMockFile('domains.txt', 'google.com');
    const dataTransfer = createMockDataTransfer([file]);

    fireEvent.dragEnter(container, { dataTransfer });
    expect(screen.getByTestId('page-drag-overlay')).toBeInTheDocument();

    fireEvent.dragLeave(container, { dataTransfer });
    expect(screen.queryByTestId('page-drag-overlay')).not.toBeInTheDocument();
  });

  it('opens import modal with file content when valid file is dropped', async () => {
    render(<RulesManager {...defaultProps} />);

    const container = screen.getByText('Rules management').closest('div[class*="space-y-6"]');
    if (!container) throw new Error('Container not found');

    const file = createMockFile('domains.txt', 'google.com\nyoutube.com');
    const dataTransfer = createMockDataTransfer([file]);

    fireEvent.drop(container, { dataTransfer });

    await waitFor(() => {
      expect(screen.getByText('Import rules')).toBeInTheDocument();
    });
  });

  it('shows error toast when invalid file is dropped', async () => {
    render(<RulesManager {...defaultProps} />);

    const container = screen.getByText('Rules management').closest('div[class*="space-y-6"]');
    if (!container) throw new Error('Container not found');

    const file = createMockFile('image.png', '', 'image/png');
    const dataTransfer = createMockDataTransfer([file]);

    fireEvent.drop(container, { dataTransfer });

    await waitFor(() => {
      expect(mockToastError).toHaveBeenCalledWith('Solo se permiten archivos .txt, .csv o .list');
    });
  });

  it('shows skipped files in toast when mixed files are dropped', async () => {
    render(<RulesManager {...defaultProps} />);

    const container = screen.getByText('Rules management').closest('div[class*="space-y-6"]');
    if (!container) throw new Error('Container not found');

    const validFile = createMockFile('domains.txt', 'google.com');
    const invalidFile = createMockFile('photo.jpg', '', 'image/jpeg');
    const dataTransfer = createMockDataTransfer([validFile, invalidFile]);

    fireEvent.drop(container, { dataTransfer });

    await waitFor(() => {
      expect(mockToastError).toHaveBeenCalledWith('Archivos ignorados: photo.jpg');
    });
  });

  it('renders import button that opens modal', () => {
    render(<RulesManager {...defaultProps} />);

    const importButton = screen.getByRole('button', { name: /import/i });
    expect(importButton).toBeInTheDocument();

    fireEvent.click(importButton);
    expect(screen.getByText('Import rules')).toBeInTheDocument();
  });
});
