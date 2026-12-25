import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import type { DomainRequestsTableModel } from '../../../hooks/useDomainRequestsViewModel';
import { DomainRequestsCards } from '../DomainRequestsCards';

type Row = DomainRequestsTableModel['rows'][number];

const pendingRow: Row = {
  id: 'req-1',
  domain: 'example.com',
  status: 'pending',
  statusLabel: 'Pending',
  statusClassName: 'bg-amber-100',
  reason: 'Needed in class',
  machineHostname: 'host-1',
  groupName: 'Group 1',
  isOwnGroup: false,
  groupOwnerName: 'Teacher Two',
  sourceSummary: 'Manual/API',
  formattedCreatedAt: '01/04/2026',
  blockCauseLabel: 'Blocked by rule *.example.com',
  selected: false,
  selectable: true,
  reviewable: true,
};

function renderCards(overrides: Partial<DomainRequestsTableModel> = {}) {
  const model: DomainRequestsTableModel = {
    rows: [pendingRow],
    emptyState: null,
    showGroupOwnership: false,
    canDeleteRequests: true,
    onClearFilters: vi.fn(),
    bulkSelection: {
      canSelectPage: true,
      title: 'Select',
      allPagePendingSelected: false,
      onToggleSelectPage: vi.fn(),
      onToggleRequest: vi.fn(),
    },
    pagination: {
      currentPage: 1,
      pageSize: 20,
      totalPages: 1,
      totalItems: 1,
      visibleStart: 1,
      visibleEnd: 1,
      onChangePage: vi.fn(),
    },
    onOpenApprove: vi.fn(),
    onOpenReject: vi.fn(),
    onOpenDelete: vi.fn(),
    ...overrides,
  };
  render(<DomainRequestsCards model={model} />);
  return model;
}

describe('DomainRequestsCards', () => {
  it('shows the request details and dispatches every action', () => {
    const model = renderCards();

    const card = screen.getByTestId('request-card');
    for (const text of ['example.com', 'Needed in class', 'host-1', 'Group 1', '01/04/2026']) {
      expect(card).toHaveTextContent(text);
    }
    expect(card).toHaveTextContent('Blocked by rule *.example.com');

    fireEvent.click(screen.getByRole('button', { name: 'Approve' }));
    fireEvent.click(screen.getByRole('button', { name: 'Reject' }));
    fireEvent.click(screen.getByRole('button', { name: 'Delete' }));
    fireEvent.click(screen.getByLabelText('Select example.com'));
    fireEvent.click(screen.getByLabelText('Bulk select page'));

    expect(model.onOpenApprove).toHaveBeenCalledWith('req-1');
    expect(model.onOpenReject).toHaveBeenCalledWith('req-1');
    expect(model.onOpenDelete).toHaveBeenCalledWith('req-1');
    expect(model.bulkSelection.onToggleRequest).toHaveBeenCalledWith('req-1');
    expect(model.bulkSelection.onToggleSelectPage).toHaveBeenCalled();
  });

  it('shows who owns the group only when ownership is relevant', () => {
    renderCards({ showGroupOwnership: true });
    expect(screen.getByText('Teacher Two')).toBeInTheDocument();
  });

  it('offers no actions on reviewed requests that cannot be deleted', () => {
    renderCards({
      canDeleteRequests: false,
      rows: [{ ...pendingRow, status: 'approved', selectable: false, reviewable: false }],
    });

    expect(screen.queryAllByRole('button')).toHaveLength(0);
    expect(screen.queryByLabelText('Select example.com')).not.toBeInTheDocument();
  });
});
