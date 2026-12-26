import { act, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { ClassroomAppRequest, ClassroomApprovedApp } from '@openpath/shared';

import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
import { renderWithQueryClient } from '../../../test-utils/query';
import ClassroomAppsCard, {
  defaultClassroomAppsClient,
  type ClassroomAppsClient,
} from '../ClassroomAppsCard';

const trpcMocks = vi.hoisted(() => ({
  listApprovedApps: vi.fn(),
  listAppRequests: vi.fn(),
  approveAppRequest: vi.fn(),
  rejectAppRequest: vi.fn(),
  removeApprovedApp: vi.fn(),
}));

vi.mock('../../../lib/trpc', () => ({
  trpc: {
    classrooms: {
      listApprovedApps: { query: trpcMocks.listApprovedApps },
      listAppRequests: { query: trpcMocks.listAppRequests },
      approveAppRequest: { mutate: trpcMocks.approveAppRequest },
      rejectAppRequest: { mutate: trpcMocks.rejectAppRequest },
      removeApprovedApp: { mutate: trpcMocks.removeApprovedApp },
    },
  },
}));

const PUBLISHER = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US';

function buildRequest(overrides: Partial<ClassroomAppRequest> = {}): ClassroomAppRequest {
  return {
    id: 'req-1',
    classroomId: 'classroom-1',
    publisherName: PUBLISHER,
    productName: 'VISUAL STUDIO CODE',
    displayName: 'Visual Studio Code',
    sampleBinary: 'Code.exe',
    reason: 'Clase de programación',
    clientVersion: '1.0.0',
    status: 'pending',
    requestCount: 2,
    machineHostnames: ['pc01--0a1b2c3d4e5f', 'pc02--0a1b2c3d4e5f'],
    createdAt: '2026-12-18T09:00:00.000Z',
    updatedAt: '2026-12-18T09:00:00.000Z',
    resolvedAt: null,
    resolvedBy: null,
    resolutionNote: null,
    publisherOrganization: 'MICROSOFT CORPORATION',
    interpreterWarning: true,
    ...overrides,
  };
}

function buildApproved(overrides: Partial<ClassroomApprovedApp> = {}): ClassroomApprovedApp {
  return {
    id: 'app-1',
    classroomId: 'classroom-1',
    publisherName: PUBLISHER,
    productName: 'VISUAL STUDIO CODE',
    approvedBy: 'teacher@example.com',
    approvedAt: '2026-12-18T10:00:00.000Z',
    sourceRequestId: 'req-1',
    publisherOrganization: 'MICROSOFT CORPORATION',
    interpreterWarning: true,
    ...overrides,
  };
}

function buildClient(
  approved: ClassroomApprovedApp[] = [buildApproved()],
  pending: ClassroomAppRequest[] = [buildRequest()]
) {
  const listApprovedApps = vi.fn(() => Promise.resolve(approved));
  const listAppRequests = vi.fn(() => Promise.resolve(pending));
  const approveAppRequest = vi.fn(() => Promise.resolve(buildApproved()));
  const rejectAppRequest = vi.fn(() => Promise.resolve({ ok: true as const }));
  const removeApprovedApp = vi.fn(() => Promise.resolve({ ok: true as const }));
  const client: ClassroomAppsClient = {
    listApprovedApps,
    listAppRequests,
    approveAppRequest,
    rejectAppRequest,
    removeApprovedApp,
  };
  return {
    client,
    spies: {
      listApprovedApps,
      listAppRequests,
      approveAppRequest,
      rejectAppRequest,
      removeApprovedApp,
    },
  };
}

function renderCard(client: ClassroomAppsClient, locale: 'en' | 'es' = 'en') {
  return renderWithQueryClient(
    <OpenPathI18nProvider locale={locale}>
      <ClassroomAppsCard classroomId="classroom-1" client={client} />
    </OpenPathI18nProvider>
  );
}

afterEach(() => {
  vi.restoreAllMocks();
});

describe('ClassroomAppsCard', () => {
  it('reports the pending request count after each load', async () => {
    const { client } = buildClient(
      [buildApproved()],
      [buildRequest(), buildRequest({ id: 'req-2' })]
    );
    const onPendingCountChange = vi.fn();
    renderWithQueryClient(
      <OpenPathI18nProvider locale="en">
        <ClassroomAppsCard
          classroomId="classroom-1"
          client={client}
          onPendingCountChange={onPendingCountChange}
        />
      </OpenPathI18nProvider>
    );

    await waitFor(() => expect(onPendingCountChange).toHaveBeenCalledWith(2));
  });

  it('shows product and publisher organization as the primary identity', async () => {
    const { client } = buildClient();
    renderCard(client);

    const identity = await screen.findByTestId('app-request-identity');
    expect(identity).toHaveTextContent('VISUAL STUDIO CODE · MICROSOFT CORPORATION');
    const secondary = screen.getByTestId('app-request-secondary');
    expect(secondary).toHaveTextContent('Visual Studio Code');
    expect(secondary).toHaveTextContent('Code.exe');
    expect(screen.getByText('Requested from 2 PC(s): pc01, pc02')).toBeInTheDocument();
  });

  it('does not let a misleading display name replace the signed product identity', async () => {
    const { client } = buildClient(
      [],
      [
        buildRequest({
          productName: 'SUPER GAME',
          displayName: 'Calculadora',
          publisherOrganization: 'GAME CORP',
          interpreterWarning: false,
        }),
      ]
    );
    renderCard(client);

    const identity = await screen.findByTestId('app-request-identity');
    expect(identity).toHaveTextContent('SUPER GAME · GAME CORP');
    expect(identity).not.toHaveTextContent('Calculadora');
    expect(screen.getByTestId('app-request-secondary')).toHaveTextContent('Calculadora');
  });

  it('warns about interpreter apps when approving and sends the approval', async () => {
    const user = userEvent.setup();
    const { client, spies } = buildClient();
    renderCard(client);

    const pending = await screen.findByTestId('pending-app-request');
    expect(
      within(pending).getByText('VISUAL STUDIO CODE · MICROSOFT CORPORATION')
    ).toBeInTheDocument();
    await user.click(within(pending).getByRole('button', { name: /Approve/i }));

    const dialog = await screen.findByRole('dialog');
    expect(dialog).toHaveTextContent(
      'This application can connect to addresses without going through the domain list.'
    );
    await user.click(within(dialog).getByRole('button', { name: /^Approve$/i }));

    await waitFor(() =>
      expect(spies.approveAppRequest).toHaveBeenCalledWith({ requestId: 'req-1' })
    );
  });

  it('adds the portable terminal warning for Windows Terminal', async () => {
    const user = userEvent.setup();
    const { client } = buildClient(
      [],
      [
        buildRequest({
          productName: 'WINDOWS TERMINAL',
          publisherOrganization: 'MICROSOFT CORPORATION',
          displayName: 'Windows Terminal',
          sampleBinary: 'OpenConsole.exe',
        }),
      ]
    );
    renderCard(client);

    await screen.findByText('WINDOWS TERMINAL · MICROSOFT CORPORATION');
    await user.click(screen.getByRole('button', { name: /Approve/i }));

    const dialog = await screen.findByRole('dialog');
    expect(dialog).toHaveTextContent('It would also allow launching a portable Windows Terminal.');
  });

  it('shows the empty allowed list message in Spanish', async () => {
    const { client } = buildClient([], []);
    renderCard(client, 'es');

    expect(await screen.findByText('Ninguna aplicación permitida')).toBeInTheDocument();
  });

  it('asks confirmation before rejecting and sends the note', async () => {
    const user = userEvent.setup();
    const { client, spies } = buildClient();
    renderCard(client);

    const pending = await screen.findByTestId('pending-app-request');
    await user.click(within(pending).getByRole('button', { name: /Reject/i }));

    const dialog = await screen.findByRole('dialog');
    await user.type(
      within(dialog).getByLabelText('Rejection note (optional)'),
      'No hace falta en esta asignatura'
    );
    await user.click(within(dialog).getByRole('button', { name: /Reject application/i }));

    await waitFor(() =>
      expect(spies.rejectAppRequest).toHaveBeenCalledWith({
        requestId: 'req-1',
        note: 'No hace falta en esta asignatura',
      })
    );
  });

  it('shows approver and date for allowed apps and removes with confirmation', async () => {
    const user = userEvent.setup();
    const { client, spies } = buildClient();
    renderCard(client);

    expect(await screen.findByText(/teacher@example.com/)).toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: /Remove/i }));
    const dialog = await screen.findByRole('dialog');
    await user.click(within(dialog).getByRole('button', { name: /Remove application/i }));

    await waitFor(() =>
      expect(spies.removeApprovedApp).toHaveBeenCalledWith({ approvedAppId: 'app-1' })
    );
  });

  it('shows the load error when the lists cannot be read', async () => {
    const { client, spies } = buildClient();
    spies.listApprovedApps.mockRejectedValueOnce(new Error('network down'));
    renderCard(client);

    expect(await screen.findAllByText('Could not load applications')).toHaveLength(2);
  });

  it('invalidates the pending app requests query after approving or rejecting', async () => {
    const user = userEvent.setup();
    const { client, spies } = buildClient();
    const { queryClient } = renderCard(client);
    const invalidateSpy = vi.spyOn(queryClient, 'invalidateQueries');

    const pending = await screen.findByTestId('pending-app-request');
    await user.click(within(pending).getByRole('button', { name: /Approve/i }));
    const approveDialog = await screen.findByRole('dialog');
    await user.click(within(approveDialog).getByRole('button', { name: /^Approve$/i }));
    await waitFor(() =>
      expect(spies.approveAppRequest).toHaveBeenCalledWith({ requestId: 'req-1' })
    );
    await waitFor(() =>
      expect(invalidateSpy).toHaveBeenCalledWith({
        queryKey: ['classroom-apps', 'requests', 'pending'],
      })
    );

    const pendingAgain = await screen.findByTestId('pending-app-request');
    await user.click(within(pendingAgain).getByRole('button', { name: /Reject/i }));
    const rejectDialog = await screen.findByRole('dialog');
    await user.click(within(rejectDialog).getByRole('button', { name: /Reject application/i }));
    await waitFor(() =>
      expect(spies.rejectAppRequest).toHaveBeenCalledWith({ requestId: 'req-1' })
    );
    await waitFor(() => expect(invalidateSpy).toHaveBeenCalledTimes(2));
  });

  it('keeps the dialog open with an error when the action fails', async () => {
    const user = userEvent.setup();
    const { client, spies } = buildClient();
    spies.approveAppRequest.mockRejectedValueOnce(new Error('conflict'));
    renderCard(client);

    const pending = await screen.findByTestId('pending-app-request');
    await user.click(within(pending).getByRole('button', { name: /Approve/i }));
    const dialog = await screen.findByRole('dialog');
    await user.click(within(dialog).getByRole('button', { name: /^Approve$/i }));

    expect(
      await within(dialog).findByText('Could not update the application. Try again.')
    ).toBeInTheDocument();
    expect(spies.listApprovedApps).toHaveBeenCalledTimes(1);
  });

  it('rejects without a note when the note is blank', async () => {
    const user = userEvent.setup();
    const { client, spies } = buildClient();
    renderCard(client);

    const pending = await screen.findByTestId('pending-app-request');
    await user.click(within(pending).getByRole('button', { name: /Reject/i }));
    const dialog = await screen.findByRole('dialog');
    await user.type(within(dialog).getByLabelText('Rejection note (optional)'), '   ');
    await user.click(within(dialog).getByRole('button', { name: /Reject application/i }));

    await waitFor(() =>
      expect(spies.rejectAppRequest).toHaveBeenCalledWith({ requestId: 'req-1' })
    );
  });

  it('closes each dialog with Cancel or Escape without calling the action', async () => {
    const user = userEvent.setup();
    const { client, spies } = buildClient();
    renderCard(client);

    const pending = await screen.findByTestId('pending-app-request');
    const openAndClose = async (button: HTMLElement, close: 'cancel' | 'escape') => {
      await user.click(button);
      const dialog = await screen.findByRole('dialog');
      if (close === 'cancel') {
        await user.click(within(dialog).getByRole('button', { name: 'Cancel' }));
      } else {
        await user.keyboard('{Escape}');
      }
      await waitFor(() => expect(screen.queryByRole('dialog')).not.toBeInTheDocument());
    };

    const approveButton = within(pending).getByRole('button', { name: /Approve/i });
    const rejectButton = within(pending).getByRole('button', { name: /Reject/i });
    const removeButton = screen.getByRole('button', { name: /Remove/i });
    await openAndClose(approveButton, 'cancel');
    await openAndClose(approveButton, 'escape');
    await openAndClose(rejectButton, 'cancel');
    await openAndClose(rejectButton, 'escape');
    await openAndClose(removeButton, 'cancel');
    await openAndClose(removeButton, 'escape');

    expect(spies.approveAppRequest).not.toHaveBeenCalled();
    expect(spies.rejectAppRequest).not.toHaveBeenCalled();
    expect(spies.removeApprovedApp).not.toHaveBeenCalled();
  });

  it('ignores stale responses when the classroom changes while loading', async () => {
    let resolveFirst: (apps: ClassroomApprovedApp[]) => void = () => undefined;
    const firstLoad = new Promise<ClassroomApprovedApp[]>((resolve) => {
      resolveFirst = resolve;
    });
    const { client: baseClient } = buildClient();
    const client: ClassroomAppsClient = {
      ...baseClient,
      listApprovedApps: (input) =>
        input.classroomId === 'c1'
          ? firstLoad
          : Promise.resolve([buildApproved({ id: 'app-b', productName: 'APP B' })]),
      listAppRequests: (input) =>
        Promise.resolve(
          input.classroomId === 'c1' ? [buildRequest({ id: 'req-a', productName: 'APP A' })] : []
        ),
    };

    const view = renderWithQueryClient(
      <OpenPathI18nProvider locale="en">
        <ClassroomAppsCard classroomId="c1" client={client} />
      </OpenPathI18nProvider>
    );
    view.rerender(
      <OpenPathI18nProvider locale="en">
        <ClassroomAppsCard classroomId="c2" client={client} />
      </OpenPathI18nProvider>
    );

    expect(await screen.findByText('APP B · MICROSOFT CORPORATION')).toBeInTheDocument();
    await act(async () => {
      resolveFirst([buildApproved({ id: 'app-a', productName: 'APP A' })]);
      await firstLoad;
    });
    expect(screen.queryByText('APP A · MICROSOFT CORPORATION')).not.toBeInTheDocument();
    expect(screen.getByText('APP B · MICROSOFT CORPORATION')).toBeInTheDocument();
  });

  describe('a change that ends after the card has moved on', () => {
    const load = () => {
      let finish: (value: ClassroomApprovedApp) => void = () => undefined;
      const approval = new Promise<ClassroomApprovedApp>((resolve) => {
        finish = resolve;
      });
      const listApprovedApps = vi.fn(({ classroomId }: { classroomId: string }) =>
        Promise.resolve([buildApproved({ id: classroomId, productName: `APP ${classroomId}` })])
      );
      const listAppRequests = vi.fn(({ classroomId }: { classroomId: string }) =>
        Promise.resolve(classroomId === 'c1' ? [buildRequest()] : [])
      );
      const client: ClassroomAppsClient = {
        ...buildClient().client,
        listApprovedApps,
        listAppRequests,
        approveAppRequest: () => approval,
      };
      const onPendingCountChange = vi.fn();
      const card = (classroomId: string) => (
        <OpenPathI18nProvider locale="en">
          <ClassroomAppsCard
            classroomId={classroomId}
            client={client}
            onPendingCountChange={onPendingCountChange}
          />
        </OpenPathI18nProvider>
      );
      const end = () =>
        act(async () => {
          finish(buildApproved());
          await approval;
          await new Promise((resolve) => setTimeout(resolve, 20));
        });
      return { card, end, listApprovedApps, onPendingCountChange };
    };

    const startApproval = async () => {
      const user = userEvent.setup();
      const pending = await screen.findByTestId('pending-app-request');
      await user.click(within(pending).getByRole('button', { name: /Approve/i }));
      const dialog = await screen.findByRole('dialog');
      await user.click(within(dialog).getByRole('button', { name: /^Approve$/i }));
    };

    it('reloads the classroom shown now after a late approval', async () => {
      const { card, end, listApprovedApps, onPendingCountChange } = load();
      const view = renderWithQueryClient(card('c1'));
      await startApproval();

      view.rerender(card('c2'));
      expect(await screen.findByText('APP c2 · MICROSOFT CORPORATION')).toBeInTheDocument();
      await end();

      expect(screen.getByText('APP c2 · MICROSOFT CORPORATION')).toBeInTheDocument();
      expect(screen.queryByText('APP c1 · MICROSOFT CORPORATION')).not.toBeInTheDocument();
      expect(listApprovedApps).toHaveBeenLastCalledWith({ classroomId: 'c2' });
      expect(onPendingCountChange).toHaveBeenLastCalledWith(0);
    });

    it('neither reloads nor reports a count once the card is gone', async () => {
      const { card, end, listApprovedApps, onPendingCountChange } = load();
      const view = renderWithQueryClient(card('c1'));
      await startApproval();
      listApprovedApps.mockClear();
      onPendingCountChange.mockClear();

      view.unmount();
      await end();

      expect(listApprovedApps).not.toHaveBeenCalled();
      expect(onPendingCountChange).not.toHaveBeenCalled();
    });

    it('does not report the count of a load that ends once the card is gone', async () => {
      let finish: (apps: ClassroomApprovedApp[]) => void = () => undefined;
      const firstLoad = new Promise<ClassroomApprovedApp[]>((resolve) => {
        finish = resolve;
      });
      const onPendingCountChange = vi.fn();
      const view = renderWithQueryClient(
        <OpenPathI18nProvider locale="en">
          <ClassroomAppsCard
            classroomId="c1"
            client={{ ...buildClient().client, listApprovedApps: () => firstLoad }}
            onPendingCountChange={onPendingCountChange}
          />
        </OpenPathI18nProvider>
      );

      view.unmount();
      await act(async () => {
        finish([]);
        await firstLoad;
        await new Promise((resolve) => setTimeout(resolve, 20));
      });

      expect(onPendingCountChange).not.toHaveBeenCalled();
    });
  });
});

describe('defaultClassroomAppsClient', () => {
  it('forwards every call to the classrooms tRPC procedures', async () => {
    trpcMocks.listApprovedApps.mockResolvedValue([]);
    trpcMocks.listAppRequests.mockResolvedValue([]);
    trpcMocks.approveAppRequest.mockResolvedValue(buildApproved());
    trpcMocks.rejectAppRequest.mockResolvedValue({ ok: true });
    trpcMocks.removeApprovedApp.mockResolvedValue({ ok: true });

    await defaultClassroomAppsClient.listApprovedApps({ classroomId: 'classroom-1' });
    await defaultClassroomAppsClient.listAppRequests({
      classroomId: 'classroom-1',
      status: 'pending',
    });
    await defaultClassroomAppsClient.approveAppRequest({ requestId: 'req-1' });
    await defaultClassroomAppsClient.rejectAppRequest({ requestId: 'req-1', note: 'no' });
    await defaultClassroomAppsClient.removeApprovedApp({ approvedAppId: 'app-1' });

    expect(trpcMocks.listApprovedApps).toHaveBeenCalledWith({ classroomId: 'classroom-1' });
    expect(trpcMocks.listAppRequests).toHaveBeenCalledWith({
      classroomId: 'classroom-1',
      status: 'pending',
    });
    expect(trpcMocks.approveAppRequest).toHaveBeenCalledWith({ requestId: 'req-1' });
    expect(trpcMocks.rejectAppRequest).toHaveBeenCalledWith({ requestId: 'req-1', note: 'no' });
    expect(trpcMocks.removeApprovedApp).toHaveBeenCalledWith({ approvedAppId: 'app-1' });
  });
});
