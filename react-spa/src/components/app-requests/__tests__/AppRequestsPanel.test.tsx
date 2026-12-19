import { render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { ClassroomAppRequest, ClassroomApprovedApp } from '@openpath/shared';

import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
import AppRequestsPanel from '../AppRequestsPanel';
import type { ClassroomAppsClient } from '../../classrooms/ClassroomAppsCard';

const PUBLISHER = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US';

function buildRequest(overrides: Partial<ClassroomAppRequest> = {}): ClassroomAppRequest {
  return {
    id: 'req-1',
    classroomId: 'classroom-1',
    publisherName: PUBLISHER,
    productName: 'VISUAL STUDIO CODE',
    displayName: 'Visual Studio Code',
    sampleBinary: 'Code.exe',
    reason: null,
    clientVersion: '1.0.0',
    status: 'pending',
    requestCount: 1,
    machineHostnames: ['pc01'],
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

function buildApproved(): ClassroomApprovedApp {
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
  };
}

function buildClient(): {
  client: ClassroomAppsClient;
  spies: Record<string, ReturnType<typeof vi.fn>>;
} {
  const listApprovedApps = vi.fn(() => Promise.resolve([]));
  const listAppRequests = vi.fn(() => Promise.resolve([buildRequest()]));
  const approveAppRequest = vi.fn(() => Promise.resolve(buildApproved()));
  const rejectAppRequest = vi.fn(() => Promise.resolve({ ok: true as const }));
  const removeApprovedApp = vi.fn(() => Promise.resolve({ ok: true as const }));
  return {
    client: {
      listApprovedApps,
      listAppRequests,
      approveAppRequest,
      rejectAppRequest,
      removeApprovedApp,
    },
    spies: {
      listApprovedApps,
      listAppRequests,
      approveAppRequest,
      rejectAppRequest,
      removeApprovedApp,
    },
  };
}

afterEach(() => {
  vi.restoreAllMocks();
});

describe('AppRequestsPanel', () => {
  it('lists pending requests across classrooms and approves them', async () => {
    const user = userEvent.setup();
    const { client, spies } = buildClient();
    render(
      <OpenPathI18nProvider locale="en">
        <AppRequestsPanel client={client} />
      </OpenPathI18nProvider>
    );

    expect(
      await screen.findByText('VISUAL STUDIO CODE · MICROSOFT CORPORATION')
    ).toBeInTheDocument();
    expect(spies.listAppRequests).toHaveBeenCalledWith({ status: 'pending' });
    await user.click(screen.getByRole('button', { name: /Approve/i }));
    const dialog = await screen.findByRole('dialog');
    expect(dialog).toHaveTextContent(
      'This application can connect to addresses without going through the domain list.'
    );
    await user.click(within(dialog).getByRole('button', { name: /^Approve$/i }));
    await waitFor(() =>
      expect(spies.approveAppRequest).toHaveBeenCalledWith({ requestId: 'req-1' })
    );
  });

  it('shows the reason, classroom display name and requesting machines', async () => {
    const { client, spies } = buildClient();
    spies.listAppRequests.mockResolvedValue([
      buildRequest({
        classroomId: 'cls-1',
        reason: 'Para la práctica de electrónica',
        requestCount: 3,
        machineHostnames: ['pc01', 'pc02', 'pc03', 'pc04'],
      }),
    ]);
    const listClassrooms = vi.fn(() =>
      Promise.resolve([{ id: 'cls-1', displayName: 'Aula 2B', name: 'aula-2b' }])
    );
    render(
      <OpenPathI18nProvider locale="en">
        <AppRequestsPanel client={{ ...client, listClassrooms }} />
      </OpenPathI18nProvider>
    );

    expect(await screen.findByText('Para la práctica de electrónica')).toBeInTheDocument();
    expect(screen.getByText('Classroom: Aula 2B')).toBeInTheDocument();
    expect(screen.getByText('Requested from 3 PC(s): pc01, pc02, pc03')).toBeInTheDocument();
    expect(listClassrooms).toHaveBeenCalledTimes(1);
  });

  it('rejects a request with a note from the global panel', async () => {
    const user = userEvent.setup();
    const { client, spies } = buildClient();
    render(
      <OpenPathI18nProvider locale="en">
        <AppRequestsPanel client={client} />
      </OpenPathI18nProvider>
    );

    await screen.findByText('VISUAL STUDIO CODE · MICROSOFT CORPORATION');
    await user.click(screen.getByRole('button', { name: /Reject/i }));
    const dialog = await screen.findByRole('dialog');
    await user.type(within(dialog).getByLabelText('Rejection note (optional)'), 'No procede');
    await user.click(within(dialog).getByRole('button', { name: /Reject application/i }));
    await waitFor(() =>
      expect(spies.rejectAppRequest).toHaveBeenCalledWith({
        requestId: 'req-1',
        note: 'No procede',
      })
    );
  });

  it('shows the classroom name instead of its id', async () => {
    const { client } = buildClient();
    render(
      <OpenPathI18nProvider locale="en">
        <AppRequestsPanel
          client={{
            ...client,
            listClassrooms: () =>
              Promise.resolve([{ id: 'classroom-1', displayName: 'Lab 3', name: 'lab-3' }]),
          }}
        />
      </OpenPathI18nProvider>
    );

    expect(await screen.findByText('Classroom: Lab 3')).toBeInTheDocument();
    expect(screen.queryByText('Classroom: classroom-1')).not.toBeInTheDocument();
  });

  it('falls back to the classroom id when names cannot be loaded', async () => {
    const { client } = buildClient();
    render(
      <OpenPathI18nProvider locale="en">
        <AppRequestsPanel
          client={{ ...client, listClassrooms: () => Promise.reject(new Error('down')) }}
        />
      </OpenPathI18nProvider>
    );

    expect(await screen.findByText('Classroom: classroom-1')).toBeInTheDocument();
  });
});
