import { fireEvent, render, screen, within } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import type { DomainRequestsDialogsModel } from '../../../hooks/useDomainRequestsViewModel';
import { DomainRequestsDialogs } from '../DomainRequestsDialogs';
import { OpenPathI18nProvider } from '../../../i18n/product-i18n';

const request = {
  domain: 'example.com',
  machineHostname: 'host-1',
  groupName: 'Grupo 1',
} as const;

function buildModel(
  overrides: Partial<DomainRequestsDialogsModel> = {}
): DomainRequestsDialogsModel {
  return {
    bulkConfirm: null,
    bulkIncludesLocalAccess: false,
    approveModal: { open: false, request: null },
    rejectModal: { open: false, request: null },
    deleteModal: { open: false, request: null },
    rejectionReason: '',
    actionsLoading: false,
    approveScope: 'host',
    approveUnblock: false,
    approveDuration: 'permanent',
    onApproveScopeChange: vi.fn(),
    onApproveUnblockChange: vi.fn(),
    onApproveDurationChange: vi.fn(),
    onBulkConfirmClose: vi.fn(),
    onBulkApproveConfirm: vi.fn(),
    onBulkRejectConfirm: vi.fn(),
    onApproveClose: vi.fn(),
    onApproveConfirm: vi.fn(),
    onRejectClose: vi.fn(),
    onRejectConfirm: vi.fn(),
    onRejectReasonChange: vi.fn(),
    onDeleteClose: vi.fn(),
    onDeleteConfirm: vi.fn(),
    ...overrides,
  };
}

describe('DomainRequestsDialogs', () => {
  it('confirms bulk approvals and propagates single-request rejection input', () => {
    const onBulkApproveConfirm = vi.fn();
    const onRejectReasonChange = vi.fn();

    render(
      <DomainRequestsDialogs
        model={buildModel({
          bulkConfirm: { mode: 'approve', requestIds: ['req-1', 'req-2'] },
          rejectModal: { open: true, request },
          onBulkApproveConfirm,
          onRejectReasonChange,
        })}
      />
    );

    fireEvent.click(
      within(screen.getByRole('dialog', { name: 'Approve requests' })).getByRole('button', {
        name: 'Confirm',
      })
    );
    fireEvent.change(screen.getByPlaceholderText('Explain why this request is rejected...'), {
      target: { value: 'No aplica' },
    });

    expect(onBulkApproveConfirm).toHaveBeenCalledWith(['req-1', 'req-2']);
    expect(onRejectReasonChange).toHaveBeenCalledWith('No aplica');
  });

  it.each([
    ['file://', 'Files on the computer', /opens every file/],
    ['localhost', 'Local servers (localhost)', /opens every local server/],
  ])('explains what approving a %s request opens', (domain, label, warning) => {
    render(
      <DomainRequestsDialogs
        model={buildModel({ approveModal: { open: true, request: { ...request, domain } } })}
      />
    );

    const dialog = screen.getByRole('dialog', { name: 'Approve request' });
    expect(
      within(dialog).getByText(`Approve access to ${label} requested by host-1`)
    ).toBeInTheDocument();
    expect(within(dialog).getByText(warning)).toBeInTheDocument();
    expect(within(dialog).queryByText('Approval scope')).not.toBeInTheDocument();
    expect(within(dialog).getByText('Approval duration')).toBeInTheDocument();
  });

  it('warns when a bulk approval includes local access', () => {
    const bulkConfirm = { mode: 'approve' as const, requestIds: ['req-1'] };
    const { rerender } = render(
      <DomainRequestsDialogs model={buildModel({ bulkConfirm, bulkIncludesLocalAccess: true })} />
    );
    expect(screen.getByText(/opens all of them permanently/)).toBeInTheDocument();

    rerender(<DomainRequestsDialogs model={buildModel({ bulkConfirm })} />);
    expect(screen.queryByText(/opens all of them permanently/)).not.toBeInTheDocument();
  });

  it('disables empty bulk approvals and closes the confirmation dialog', () => {
    const onBulkApproveConfirm = vi.fn();
    const onBulkConfirmClose = vi.fn();

    render(
      <DomainRequestsDialogs
        model={buildModel({
          bulkConfirm: { mode: 'approve', requestIds: [] },
          onBulkApproveConfirm,
          onBulkConfirmClose,
        })}
      />
    );

    const dialog = screen.getByRole('dialog', { name: 'Approve requests' });
    expect(within(dialog).getByRole('button', { name: 'Confirm' })).toBeDisabled();

    fireEvent.click(within(dialog).getByRole('button', { name: 'Cancel' }));

    expect(onBulkApproveConfirm).not.toHaveBeenCalled();
    expect(onBulkConfirmClose).toHaveBeenCalled();
  });

  it('confirms bulk rejections with and without a reason', () => {
    const onBulkRejectConfirm = vi.fn();
    const { rerender } = render(
      <DomainRequestsDialogs
        model={buildModel({
          bulkConfirm: {
            mode: 'reject',
            requestIds: ['req-1', 'req-2'],
            rejectReason: 'Duplicado',
          },
          onBulkRejectConfirm,
        })}
      />
    );

    let dialog = screen.getByRole('dialog', { name: 'Reject requests' });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm' }));

    expect(screen.getByText('Duplicado')).toBeInTheDocument();
    expect(onBulkRejectConfirm).toHaveBeenCalledWith(['req-1', 'req-2'], 'Duplicado');

    rerender(
      <DomainRequestsDialogs
        model={buildModel({
          bulkConfirm: { mode: 'reject', requestIds: ['req-3'] },
          onBulkRejectConfirm,
        })}
      />
    );

    dialog = screen.getByRole('dialog', { name: 'Reject requests' });
    fireEvent.click(within(dialog).getByRole('button', { name: 'Confirm' }));

    expect(screen.getByText('Reason (optional): (no reason)')).toBeInTheDocument();
    expect(onBulkRejectConfirm).toHaveBeenLastCalledWith(['req-3'], undefined);
  });

  it('requires explicit unblock for blocked_by_rule', () => {
    const onApproveUnblockChange = vi.fn();
    const blockedRequest = {
      ...request,
      blockCause: { kind: 'blocked_by_rule' as const, matchedRule: '*.google.com' },
    };

    const { rerender } = render(
      <DomainRequestsDialogs
        model={buildModel({
          approveModal: { open: true, request: blockedRequest },
          onApproveUnblockChange,
        })}
      />
    );

    expect(screen.getByText(/Explicitly blocked by rule \*\.google\.com/i)).toBeInTheDocument();
    expect(screen.getByRole('checkbox')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Confirm' })).toBeDisabled();

    fireEvent.click(screen.getByRole('checkbox'));
    expect(onApproveUnblockChange).toHaveBeenCalledWith(true);
    expect(screen.getByRole('button', { name: 'Confirm' })).toBeDisabled();

    rerender(
      <DomainRequestsDialogs
        model={buildModel({
          approveModal: { open: true, request: blockedRequest },
          approveUnblock: true,
        })}
      />
    );

    expect(screen.getByRole('button', { name: 'Confirm' })).toBeEnabled();
  });

  it('warns that removing a broader blocking rule unblocks the whole family', () => {
    const broaderRequest = {
      ...request,
      domain: 'gemini.google.com',
      blockCause: { kind: 'blocked_by_rule' as const, matchedRule: '*.google.com' },
    };

    render(
      <DomainRequestsDialogs
        model={buildModel({ approveModal: { open: true, request: broaderRequest } })}
      />
    );

    expect(
      screen.getByText(
        /Removing \*\.google\.com unblocks all of google\.com and its subdomains, not only gemini\.google\.com/i
      )
    ).toBeInTheDocument();
    expect(
      screen.getByRole('checkbox', {
        name: /Remove the blocking rule \*\.google\.com \(unblocks all of google\.com\)/i,
      })
    ).toBeInTheDocument();
  });

  it('does not warn about the family when the blocking rule targets only the host', () => {
    const exactRequest = {
      ...request,
      domain: 'gemini.google.com',
      blockCause: { kind: 'blocked_by_rule' as const, matchedRule: 'gemini.google.com' },
    };

    render(
      <DomainRequestsDialogs
        model={buildModel({ approveModal: { open: true, request: exactRequest } })}
      />
    );

    expect(screen.queryByText(/unblocks all of/i)).not.toBeInTheDocument();
    expect(
      screen.getByRole('checkbox', { name: 'Remove the blocking rule gemini.google.com' })
    ).toBeInTheDocument();
  });

  it('approves a localhost request', () => {
    const onApproveConfirm = vi.fn();
    const localhostRequest = { ...request, domain: 'localhost' };

    render(
      <DomainRequestsDialogs
        model={buildModel({
          approveModal: { open: true, request: localhostRequest },
          onApproveConfirm,
        })}
      />
    );

    expect(screen.getByText(/Approve access to Local servers \(localhost\)/i)).toBeInTheDocument();
    fireEvent.click(
      within(screen.getByRole('dialog', { name: 'Approve request' })).getByRole('button', {
        name: 'Confirm',
      })
    );
    expect(onApproveConfirm).toHaveBeenCalled();
  });

  it('confirms single approve and delete dialogs', () => {
    const onApproveConfirm = vi.fn();
    const onDeleteConfirm = vi.fn();
    const onDeleteClose = vi.fn();

    render(
      <DomainRequestsDialogs
        model={buildModel({
          approveModal: { open: true, request },
          deleteModal: { open: true, request },
          onApproveConfirm,
          onDeleteConfirm,
          onDeleteClose,
        })}
      />
    );

    fireEvent.click(
      within(screen.getByRole('dialog', { name: 'Approve request' })).getByRole('button', {
        name: 'Confirm',
      })
    );
    fireEvent.click(
      within(screen.getByRole('dialog', { name: 'Delete request' })).getByRole('button', {
        name: 'Delete',
      })
    );
    fireEvent.click(
      within(screen.getByRole('dialog', { name: 'Delete request' })).getByRole('button', {
        name: 'Cancel',
      })
    );

    expect(screen.getByText('This action cannot be undone.')).toBeInTheDocument();
    expect(onApproveConfirm).toHaveBeenCalled();
    expect(onDeleteConfirm).toHaveBeenCalled();
    expect(onDeleteClose).toHaveBeenCalled();
  });

  it('offers the five duration options and hides class duration when unavailable', () => {
    const onApproveDurationChange = vi.fn();
    const { rerender } = render(
      <OpenPathI18nProvider locale="es">
        <DomainRequestsDialogs
          model={buildModel({
            approveModal: { open: true, request },
            onApproveDurationChange,
          })}
        />
      </OpenPathI18nProvider>
    );

    const dialog = screen.getByRole('dialog', { name: 'Aprobar solicitud' });
    expect(within(dialog).getByText('Duración de la aprobación')).toBeInTheDocument();
    expect(within(dialog).getByText('Permanente')).toBeInTheDocument();
    expect(within(dialog).getByText('1 hora')).toBeInTheDocument();
    expect(within(dialog).getByText('2 horas')).toBeInTheDocument();
    expect(within(dialog).getByText('Solo hoy')).toBeInTheDocument();
    expect(within(dialog).queryByText('Hasta que acabe la clase')).not.toBeInTheDocument();
    expect(dialog.querySelectorAll('input[name="approval-duration"]')).toHaveLength(4);

    rerender(
      <OpenPathI18nProvider locale="es">
        <DomainRequestsDialogs
          model={buildModel({
            approveModal: {
              open: true,
              request: { ...request, classDurationAvailable: true },
            },
            onApproveDurationChange,
          })}
        />
      </OpenPathI18nProvider>
    );

    expect(screen.getByText('Hasta que acabe la clase')).toBeInTheDocument();
    const oneHour = screen.getByRole('radio', { name: '1 hora' });
    fireEvent.click(oneHour);
    expect(onApproveDurationChange).toHaveBeenCalledWith('1h');
  });

  it('disables non-permanent durations while unblock is selected', () => {
    render(
      <DomainRequestsDialogs
        model={buildModel({
          approveModal: {
            open: true,
            request: {
              ...request,
              classDurationAvailable: true,
              blockCause: { kind: 'blocked_by_rule' as const, matchedRule: '*.example.com' },
            },
          },
          approveUnblock: true,
        })}
      />
    );

    expect(screen.getByRole('radio', { name: 'Permanent' })).toBeEnabled();
    expect(screen.getByRole('radio', { name: 'Until class ends' })).toBeDisabled();
    expect(screen.getByRole('radio', { name: '1 hour' })).toBeDisabled();
    expect(screen.getByRole('radio', { name: '2 hours' })).toBeDisabled();
    expect(screen.getByRole('radio', { name: 'Today only' })).toBeDisabled();
    expect(
      screen.getByText('Removing a block can only be approved permanently.')
    ).toBeInTheDocument();
  });

  it('lists durations from shortest to longest and keeps permanent last', () => {
    render(
      <DomainRequestsDialogs
        model={buildModel({
          approveModal: { open: true, request: { ...request, classDurationAvailable: true } },
        })}
      />
    );

    const values = Array.from(
      document.querySelectorAll<HTMLInputElement>('input[name="approval-duration"]')
    ).map((input) => input.value);
    expect(values).toEqual(['class', '1h', '2h', 'end_of_day', 'permanent']);
    expect(screen.getByRole('radio', { name: 'Permanent' })).toBeChecked();
    expect(
      screen.queryByText('Removing a block can only be approved permanently.')
    ).not.toBeInTheDocument();
  });
});
