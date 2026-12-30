import { act, fireEvent, screen, waitFor, within } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import Dashboard from '../Dashboard';
import { renderWithQueryClient } from '../../test-utils/query';
import { OpenPathI18nProvider } from '../../i18n/product-i18n';

const mocks = vi.hoisted(() => ({
  classroomsList: vi.fn(),
  groupsList: vi.fn(),
  requestsStats: vi.fn(),
  listAppRequests: vi.fn(),
  reportError: vi.fn(),
}));

vi.mock('../../lib/trpc', () => ({
  trpc: {
    classrooms: {
      list: { query: (): unknown => mocks.classroomsList() },
      listAppRequests: { query: (input: unknown): unknown => mocks.listAppRequests(input) },
    },
    groups: {
      list: { query: (): unknown => mocks.groupsList() },
    },
    requests: {
      stats: { query: (): unknown => mocks.requestsStats() },
    },
  },
}));

vi.mock('../../lib/reportError', () => ({
  reportError: (...args: unknown[]): unknown => mocks.reportError(...args),
}));

let queryClient: ReturnType<typeof renderWithQueryClient>['queryClient'] | null = null;

function renderDashboard(props?: React.ComponentProps<typeof Dashboard>) {
  const rendered = renderWithQueryClient(
    <OpenPathI18nProvider locale="en">
      <Dashboard {...props} />
    </OpenPathI18nProvider>
  );
  queryClient = rendered.queryClient;
  return rendered;
}

afterEach(() => {
  queryClient?.clear();
  queryClient = null;
  vi.useRealTimers();
});

const HOUR = 3_600_000;
const DAY = 24 * HOUR;

function freezeLocalNoon(): void {
  vi.useFakeTimers({ toFake: ['Date'] });
  vi.setSystemTime(new Date(2026, 11, 29, 12, 0, 0, 0));
}

const classroomApi = (overrides: Record<string, unknown> = {}) => {
  const name = typeof overrides.name === 'string' ? overrides.name : 'Aula 1';
  return {
    id: 'c1',
    name,
    displayName: name,
    defaultGroupId: 'g1',
    defaultGroupDisplayName: 'Grupo 1',
    activeGroupId: null,
    activeGroupUnrestricted: false,
    currentGroupId: 'g1',
    currentGroupDisplayName: 'Grupo 1',
    currentGroupSource: 'default',
    status: 'operational',
    machineCount: 0,
    onlineMachineCount: 0,
    machines: [],
    ...overrides,
  };
};

const groupApi = (overrides: Record<string, unknown> = {}) => ({
  id: 'g1',
  name: 'Grupo 1',
  displayName: 'Descripción',
  enabled: true,
  status: 'Active',
  whitelistCount: 0,
  blockedSubdomainCount: 0,
  blockedPathCount: 0,
  ...overrides,
});

const stats = (pending: number) => ({ total: pending, pending, approved: 0, rejected: 0 });

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (reason: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function noGroupClassroom() {
  return classroomApi({
    id: 'c1',
    name: 'Aula 1',
    currentGroupId: null,
    currentGroupDisplayName: null,
    currentGroupSource: 'none',
    defaultGroupId: null,
    machineCount: 1,
  });
}

beforeEach(() => {
  for (const fn of Object.values(mocks)) fn.mockReset();
  mocks.classroomsList.mockResolvedValue([classroomApi()]);
  mocks.groupsList.mockResolvedValue([groupApi()]);
  mocks.requestsStats.mockResolvedValue(stats(0));
  mocks.listAppRequests.mockResolvedValue([]);
});

describe('Dashboard header', () => {
  it('shows only the checking status while loading', () => {
    mocks.classroomsList.mockReturnValue(new Promise(() => undefined));
    mocks.groupsList.mockReturnValue(new Promise(() => undefined));
    mocks.requestsStats.mockReturnValue(new Promise(() => undefined));
    mocks.listAppRequests.mockReturnValue(new Promise(() => undefined));

    renderDashboard();

    const status = screen.getByTestId('dashboard-system-status');
    expect(status).toHaveTextContent('Checking status...');
    expect(screen.queryByText('No alerts')).not.toBeInTheDocument();
    expect(screen.queryByText('Needs attention')).not.toBeInTheDocument();
    expect(screen.queryByRole('heading', { name: 'Classrooms' })).not.toBeInTheDocument();
    expect(screen.queryByTestId('dashboard-classroom-c1')).not.toBeInTheDocument();
  });

  it('shows the number of notices and the last check when everything was checked', async () => {
    mocks.classroomsList.mockResolvedValue([noGroupClassroom()]);

    renderDashboard();

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('1 alert');
    });
    expect(screen.queryByText('No alerts')).not.toBeInTheDocument();
    expect(screen.getByText(/^Last check:/)).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Retry' })).not.toBeInTheDocument();
  });

  it('adds the incomplete message, what is missing and retry when notices may be missing', async () => {
    mocks.classroomsList.mockResolvedValue([noGroupClassroom()]);
    mocks.requestsStats.mockRejectedValue(new Error('page stats down'));

    renderDashboard();

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('1 alert');
    });
    expect(screen.getByText('Some checks could not be completed')).toBeInTheDocument();
    expect(screen.getByText('Not checked: page requests.')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Retry' })).toBeInTheDocument();
    expect(screen.getByText(/^Last check:/)).toBeInTheDocument();
    expect(screen.queryByText('No alerts')).not.toBeInTheDocument();
  });

  it('shows no alerts with what is checked and the last check when complete', async () => {
    renderDashboard();

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('No alerts');
    });
    expect(
      screen.getByText('Checks classroom browsing, absent computers and pending requests.')
    ).toBeInTheDocument();
    expect(screen.getByText(/^Last check:/)).toBeInTheDocument();
    expect(screen.queryByText('Needs attention')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Retry' })).not.toBeInTheDocument();
  });

  it('shows only the incomplete title when there are no notices and something is missing', async () => {
    mocks.requestsStats.mockRejectedValue(new Error('page stats down'));

    renderDashboard();

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent(
        'Some checks could not be completed'
      );
    });
    expect(screen.getByText('Not checked: page requests.')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Retry' })).toBeInTheDocument();
    expect(screen.getByText(/^Last check:/)).toBeInTheDocument();
    expect(screen.queryByText('No alerts')).not.toBeInTheDocument();
    expect(screen.queryByText('Needs attention')).not.toBeInTheDocument();
  });

  it('lists manual free browsing classrooms under no alerts', async () => {
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        id: 'c1',
        currentGroupId: null,
        currentGroupDisplayName: null,
        currentGroupSource: 'none',
        activeGroupUnrestricted: true,
        machineCount: 0,
      }),
    ]);

    renderDashboard();

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('No alerts');
    });
    expect(screen.getByText('1 classroom was manually set to free browsing.')).toBeInTheDocument();
    expect(screen.getByText('Free browsing · manual')).toBeInTheDocument();
  });

  it('joins every missing item in the documented order', async () => {
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        currentGroupId: 'not-in-list',
        currentGroupDisplayName: null,
        currentGroupSource: 'schedule',
      }),
    ]);
    mocks.groupsList.mockRejectedValue(new Error('groups down'));
    mocks.requestsStats.mockRejectedValue(new Error('pages down'));
    mocks.listAppRequests.mockResolvedValue([{ classroomId: 'gone' }]);

    renderDashboard();

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent(
        'Some checks could not be completed'
      );
    });
    expect(
      screen.getByText(
        'Not checked: groups, page requests, applications from a classroom that is not listed.'
      )
    ).toBeInTheDocument();
  });

  it('lists failing classrooms, unverified groups and orphan applications in order', async () => {
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        currentGroupId: 'not-in-list',
        currentGroupDisplayName: null,
        currentGroupSource: 'schedule',
      }),
    ]);
    mocks.groupsList.mockResolvedValue([]);
    mocks.requestsStats.mockRejectedValue(new Error('pages down'));
    mocks.listAppRequests.mockResolvedValue([{ classroomId: 'gone' }]);

    renderDashboard();

    await waitFor(() => {
      expect(screen.getByText(/Not checked:/)).toBeInTheDocument();
    });
    expect(
      screen.getByText(
        'Not checked: page requests, the group of 1 classroom, applications from a classroom that is not listed.'
      )
    ).toBeInTheDocument();
  });

  it('checks everything again when retry is pressed', async () => {
    mocks.requestsStats.mockRejectedValue(new Error('page stats down'));

    renderDashboard();

    const retryButton = await screen.findByRole('button', { name: 'Retry' });
    expect(await screen.findByText('Some checks could not be completed')).toBeInTheDocument();
    const callsBefore = {
      classroomsList: mocks.classroomsList.mock.calls.length,
      groupsList: mocks.groupsList.mock.calls.length,
      requestsStats: mocks.requestsStats.mock.calls.length,
      listAppRequests: mocks.listAppRequests.mock.calls.length,
    };

    mocks.requestsStats.mockResolvedValue(stats(0));
    fireEvent.click(retryButton);

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('No alerts');
      expect(screen.queryByRole('button', { name: 'Retry' })).not.toBeInTheDocument();
      expect(screen.queryByText(/Not checked:/)).not.toBeInTheDocument();
    });
    expect(mocks.requestsStats.mock.calls.length).toBeGreaterThan(callsBefore.requestsStats);
    expect(mocks.classroomsList.mock.calls.length).toBeGreaterThan(callsBefore.classroomsList);
  });
});

describe('Dashboard attention notices', () => {
  it('shows every notice type and sends each button to its exact destination', async () => {
    const now = Date.now();
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        id: 'c1',
        name: 'Aula 1',
        currentGroupId: null,
        currentGroupDisplayName: null,
        currentGroupSource: 'none',
        defaultGroupId: null,
        machineCount: 1,
      }),
      classroomApi({
        id: 'c2',
        name: 'Aula 2',
        currentGroupId: 'g-off',
        currentGroupDisplayName: 'FP',
        currentGroupSource: 'schedule',
        defaultGroupId: null,
        machineCount: 2,
      }),
      classroomApi({
        id: 'c3',
        name: 'Aula 3',
        defaultGroupId: 'g1',
        currentGroupId: 'g1',
        currentGroupSource: 'default',
        machineCount: 4,
        onlineMachineCount: 3,
        machines: [
          ...Array.from({ length: 3 }, (_, index) => ({
            id: `m${String(index)}`,
            hostname: `PC${String(index + 1)}`,
            lastSeen: new Date(now - HOUR).toISOString(),
            status: 'online',
          })),
          {
            id: 'm-old',
            hostname: 'PC7--0123456789ab',
            lastSeen: new Date(now - 10 * DAY).toISOString(),
            status: 'offline',
          },
        ],
      }),
      classroomApi({
        id: 'c4',
        name: 'Aula 4',
        machineCount: 0,
      }),
    ]);
    mocks.groupsList.mockResolvedValue([
      groupApi(),
      groupApi({ id: 'g-off', name: 'FP', enabled: false, status: 'Inactive' }),
    ]);
    mocks.listAppRequests.mockResolvedValue([{ classroomId: 'c4' }]);
    mocks.requestsStats.mockResolvedValue(stats(3));

    const onNavigateToClassroom = vi.fn();
    const onNavigateToDomainRequests = vi.fn();
    renderDashboard({ onNavigateToClassroom, onNavigateToDomainRequests });

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('5 alerts');
    });

    const region = screen.getByRole('region', { name: 'Needs attention' });
    expect(
      within(region).getByText('Free browsing: the classroom has no group')
    ).toBeInTheDocument();
    expect(
      within(region).getByText('Free browsing: the group "FP" is disabled')
    ).toBeInTheDocument();
    expect(
      within(region).getByText('1 computer has not connected for over 7 days')
    ).toBeInTheDocument();
    expect(within(region).getByText('PC7')).toBeInTheDocument();
    expect(within(region).getByText('1 application pending approval')).toBeInTheDocument();
    expect(within(region).getByText('3 pending page requests')).toBeInTheDocument();

    fireEvent.click(within(region).getByRole('button', { name: 'Open classroom: Aula 1' }));
    fireEvent.click(within(region).getByRole('button', { name: 'Open classroom: Aula 2' }));
    fireEvent.click(within(region).getByRole('button', { name: 'View computers: Aula 3' }));
    fireEvent.click(within(region).getByRole('button', { name: 'Review: Aula 4' }));
    fireEvent.click(within(region).getByRole('button', { name: 'Review: page requests' }));

    expect(onNavigateToClassroom).toHaveBeenNthCalledWith(1, { id: 'c1', name: 'Aula 1' });
    expect(onNavigateToClassroom).toHaveBeenNthCalledWith(2, { id: 'c2', name: 'Aula 2' });
    expect(onNavigateToClassroom).toHaveBeenNthCalledWith(
      3,
      { id: 'c3', name: 'Aula 3' },
      'machines'
    );
    expect(onNavigateToClassroom).toHaveBeenNthCalledWith(4, { id: 'c4', name: 'Aula 4' }, 'apps');
    expect(onNavigateToDomainRequests).toHaveBeenCalledTimes(1);
    expect(onNavigateToDomainRequests).toHaveBeenCalledWith({ scope: 'all' });
  });

  it('summarises four or more absent computers with names and how many more', async () => {
    const now = Date.now();
    const recent = Array.from({ length: 20 }, (_, index) => ({
      id: `recent-${String(index)}`,
      hostname: `R${String(index)}`,
      lastSeen: new Date(now - HOUR).toISOString(),
      status: 'online',
    }));
    const old = ['PC1', 'PC2', 'PC3', 'PC4', 'PC5'].map((hostname, index) => ({
      id: `old-${hostname}`,
      hostname,
      lastSeen: new Date(now - (8 + index) * DAY).toISOString(),
      status: 'offline',
    }));
    mocks.classroomsList.mockResolvedValue([
      classroomApi({ machines: [...recent, ...old], machineCount: 25, onlineMachineCount: 20 }),
    ]);

    renderDashboard();

    await waitFor(() => {
      expect(
        screen.getByText('5 computers have not connected for over 7 days')
      ).toBeInTheDocument();
    });
    expect(screen.getByText('PC5, PC4, PC3 and 2 more')).toBeInTheDocument();
  });

  it('omits the buttons when no navigation callbacks are provided', async () => {
    mocks.classroomsList.mockResolvedValue([noGroupClassroom()]);
    mocks.requestsStats.mockResolvedValue(stats(2));

    renderDashboard();

    await waitFor(() => {
      expect(screen.getByText('Needs attention')).toBeInTheDocument();
    });
    expect(screen.queryAllByRole('button')).toEqual([]);
    expect(screen.getByTestId('dashboard-classroom-c1').tagName).toBe('DIV');
  });
});

describe('Dashboard classroom list', () => {
  it('opens a classroom row without a tab', async () => {
    const onNavigateToClassroom = vi.fn();
    renderDashboard({ onNavigateToClassroom });

    const row = await screen.findByTestId('dashboard-classroom-c1');
    expect(row.tagName).toBe('BUTTON');
    fireEvent.click(row);

    expect(onNavigateToClassroom).toHaveBeenCalledTimes(1);
    expect(onNavigateToClassroom).toHaveBeenCalledWith({ id: 'c1', name: 'Aula 1' });
  });

  it('shows the unchecked label for an unknown group without showing its id', async () => {
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        currentGroupId: 'internal-group-xyz',
        currentGroupDisplayName: null,
        currentGroupSource: 'schedule',
        machineCount: 0,
      }),
    ]);
    mocks.groupsList.mockResolvedValue([]);

    renderDashboard();

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-classroom-c1')).toBeInTheDocument();
    });
    expect(screen.getByText('Group not checked')).toBeInTheDocument();
    expect(document.body.textContent).not.toContain('internal-group-xyz');
    expect(screen.getByText('Not checked: the group of 1 classroom.')).toBeInTheDocument();
  });

  it('shows the last connection when a classroom has zero computers online', async () => {
    const year = new Date().getFullYear();
    const lastSeen = new Date(year, 5, 15, 12, 0, 0);
    const expectedDate = new Intl.DateTimeFormat('en', {
      day: 'numeric',
      month: 'short',
    }).format(lastSeen);
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        machineCount: 10,
        onlineMachineCount: 0,
        machines: [
          {
            id: 'm1',
            hostname: 'PC1',
            lastSeen: lastSeen.toISOString(),
            status: 'offline',
          },
        ],
      }),
    ]);

    renderDashboard();

    const row = await screen.findByTestId('dashboard-classroom-c1');
    expect(row).toHaveTextContent(`0 of 10 · last online: ${expectedDate}`);
    expect(row).not.toHaveTextContent(String(year));
  });

  it('includes the year in the last connection when it is not the current year', async () => {
    const year = new Date().getFullYear() - 1;
    const lastSeen = new Date(year, 5, 15, 12, 0, 0);
    const expectedDate = new Intl.DateTimeFormat('en', {
      day: 'numeric',
      month: 'short',
      year: 'numeric',
    }).format(lastSeen);
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        machineCount: 10,
        onlineMachineCount: 0,
        machines: [
          {
            id: 'm1',
            hostname: 'PC1',
            lastSeen: lastSeen.toISOString(),
            status: 'offline',
          },
        ],
      }),
    ]);

    renderDashboard();

    expect(await screen.findByTestId('dashboard-classroom-c1')).toHaveTextContent(
      `0 of 10 · last online: ${expectedDate}`
    );
  });

  it('shows the no computers text for an empty classroom', async () => {
    renderDashboard();

    const row = await screen.findByTestId('dashboard-classroom-c1');
    expect(row).toHaveTextContent('No computers installed');
  });

  it('distinguishes no classrooms configured from a classrooms load error', async () => {
    mocks.classroomsList.mockResolvedValueOnce([]);
    const first = renderDashboard();

    await waitFor(() => {
      expect(screen.getByText('No classrooms configured.')).toBeInTheDocument();
    });
    expect(screen.getByText('Create the first one in "Classrooms".')).toBeInTheDocument();
    first.unmount();
    queryClient?.clear();

    mocks.classroomsList.mockRejectedValue(new Error('classrooms down'));
    renderDashboard();

    await waitFor(() => {
      expect(screen.getByText('Classrooms could not be loaded.')).toBeInTheDocument();
    });
    expect(screen.queryByText('No classrooms configured.')).not.toBeInTheDocument();
    expect(screen.getByText('Not checked: classrooms.')).toBeInTheDocument();
  });

  it('does not show the loading state or drop rows while a refresh is in progress', async () => {
    const rowData = [classroomApi()];
    mocks.classroomsList.mockResolvedValue(rowData);
    renderDashboard();

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-classroom-c1')).toBeInTheDocument();
    });
    expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('No alerts');

    const pending = deferred<typeof rowData>();
    mocks.classroomsList.mockImplementationOnce(() => pending.promise);

    fireEvent(window, new Event('focus'));

    await waitFor(() => {
      expect(mocks.classroomsList).toHaveBeenCalledTimes(2);
    });

    expect(screen.queryByText('Checking status...')).not.toBeInTheDocument();
    expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('No alerts');
    expect(screen.getByTestId('dashboard-classroom-c1')).toBeInTheDocument();

    act(() => {
      pending.resolve(rowData);
    });
    await waitFor(() => {
      expect(screen.getByTestId('dashboard-classroom-c1')).toBeInTheDocument();
    });
  });

  it('renders the same with or without the legacy navigation props', async () => {
    const onNavigateToRules = vi.fn();
    const onNavigateToGroups = vi.fn();
    const normalize = (html: string) => html.replace(/\d{1,2}:\d{2}(:\d{2})?/g, 'TIME');

    const first = renderDashboard({ onNavigateToRules, onNavigateToGroups });
    await waitFor(() => {
      expect(screen.getByTestId('dashboard-classroom-c1')).toBeInTheDocument();
    });
    expect(screen.queryByText('Quick access')).not.toBeInTheDocument();
    const withLegacyProps = normalize(first.container.innerHTML);
    first.unmount();
    queryClient?.clear();

    const second = renderDashboard();
    await waitFor(() => {
      expect(screen.getByTestId('dashboard-classroom-c1')).toBeInTheDocument();
    });
    expect(normalize(second.container.innerHTML)).toBe(withLegacyProps);
    expect(onNavigateToRules).not.toHaveBeenCalled();
    expect(onNavigateToGroups).not.toHaveBeenCalled();
  });
});

describe('Dashboard current class and machine protection', () => {
  const health = (overrides: Record<string, unknown> = {}) => ({
    status: 'HEALTHY',
    reasonCodes: [] as string[],
    firewallActive: true,
    dnsResolving: true,
    reportedAt: new Date().toISOString(),
    ...overrides,
  });

  it('shows the class end with and without a teacher, and handles other days', async () => {
    freezeLocalNoon();
    const now = Date.now();
    const end = new Date(now + HOUR);
    const time = end.toLocaleTimeString('en', { timeStyle: 'short' });
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        id: 'c1',
        name: 'Aula 1',
        currentClass: { teacherName: 'Ana', endsAt: end.toISOString() },
      }),
      classroomApi({
        id: 'c2',
        name: 'Aula 2',
        currentClass: { teacherName: null, endsAt: end.toISOString() },
      }),
      classroomApi({
        id: 'c3',
        name: 'Aula 3',
        currentClass: { teacherName: 'Ana', endsAt: new Date(now + 2 * DAY).toISOString() },
      }),
      classroomApi({
        id: 'c4',
        name: 'Aula 4',
        currentClass: { teacherName: 'Ana', endsAt: new Date(now - HOUR).toISOString() },
      }),
    ]);

    renderDashboard();

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-classroom-c1')).toBeInTheDocument();
    });
    expect(screen.getByTestId('dashboard-classroom-c1')).toHaveTextContent(`Ana · until ${time}`);
    expect(screen.getByTestId('dashboard-classroom-c2')).toHaveTextContent(`Class until ${time}`);
    const otherDay = new Date(now + 2 * DAY);
    expect(screen.getByTestId('dashboard-classroom-c3')).toHaveTextContent(
      `${otherDay.toLocaleDateString('en', { day: 'numeric', month: 'short' })}, `
    );
    expect(screen.getByTestId('dashboard-classroom-c4')).not.toHaveTextContent('until');
  });

  it('keeps the schedule class line when a manual group is applied', async () => {
    freezeLocalNoon();
    const now = Date.now();
    const end = new Date(now + HOUR);
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        activeGroupId: 'g1',
        currentGroupId: 'g1',
        currentGroupSource: 'manual',
        currentClass: { teacherName: 'Ana', endsAt: end.toISOString() },
      }),
    ]);

    renderDashboard();

    const row = await screen.findByTestId('dashboard-classroom-c1');
    expect(row).toHaveTextContent('Grupo 1 · manual');
    expect(row).toHaveTextContent(
      `Ana · until ${end.toLocaleTimeString('en', { timeStyle: 'short' })}`
    );
  });

  it('shows the row unverified count only when health reports exist', async () => {
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        machineCount: 2,
        onlineMachineCount: 2,
        machines: [
          {
            id: 'm1',
            hostname: 'PC1',
            lastSeen: new Date().toISOString(),
            status: 'online',
            health: null,
          },
          {
            id: 'm2',
            hostname: 'PC2',
            lastSeen: new Date().toISOString(),
            status: 'online',
            health: health(),
          },
        ],
      }),
    ]);

    renderDashboard();

    const row = await screen.findByTestId('dashboard-classroom-c1');
    expect(row).toHaveTextContent('2 of 2');
    expect(row).toHaveTextContent('not checked: 1');
    expect(screen.getByText('Protection checked on 1 of 2 online computers.')).toBeInTheDocument();
  });

  it('shows protection with notices and links the notice to the computers tab', async () => {
    const onNavigateToClassroom = vi.fn();
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        id: 'c1',
        name: 'Aula 1',
        machineCount: 2,
        onlineMachineCount: 2,
        machines: [
          {
            id: 'm1',
            hostname: 'PC1',
            lastSeen: new Date().toISOString(),
            status: 'online',
            health: health(),
          },
          {
            id: 'm2',
            hostname: 'PC2',
            lastSeen: new Date().toISOString(),
            status: 'online',
            health: health({ reasonCodes: ['fail_open_activated'] }),
          },
        ],
      }),
    ]);

    renderDashboard({ onNavigateToClassroom });

    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('1 alert');
    });
    expect(screen.getByText('Protection checked on 2 of 2 online computers.')).toBeInTheDocument();
    const region = screen.getByRole('region', { name: 'Needs attention' });
    expect(
      within(region).getByText('1 unprotected computer: the web filter was turned off by a failure')
    ).toBeInTheDocument();
    fireEvent.click(within(region).getByRole('button', { name: 'View computers: Aula 1' }));
    expect(onNavigateToClassroom).toHaveBeenCalledWith({ id: 'c1', name: 'Aula 1' }, 'machines');
  });

  it('shows protection without notices and is absent for an older API', async () => {
    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        machineCount: 1,
        onlineMachineCount: 1,
        machines: [
          {
            id: 'm1',
            hostname: 'PC1',
            lastSeen: new Date().toISOString(),
            status: 'online',
            health: health(),
          },
        ],
      }),
    ]);
    const first = renderDashboard();
    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('No alerts');
    });
    expect(screen.getByText('Protection checked on 1 of 1 online computers.')).toBeInTheDocument();
    first.unmount();
    queryClient?.clear();

    mocks.classroomsList.mockResolvedValue([
      classroomApi({
        machineCount: 1,
        onlineMachineCount: 1,
        machines: [
          {
            id: 'm1',
            hostname: 'PC1',
            lastSeen: new Date().toISOString(),
            status: 'online',
          },
        ],
      }),
    ]);
    renderDashboard();
    await waitFor(() => {
      expect(screen.getByTestId('dashboard-system-status')).toHaveTextContent('No alerts');
    });
    expect(screen.queryByText(/Protection checked/)).not.toBeInTheDocument();
    expect(screen.queryByText(/not checked:/)).not.toBeInTheDocument();
  });
});
