import { fireEvent, render, screen, within } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { access, request } from '../../../lib/__tests__/request-history.fixtures';
import { buildHistoryRows } from '../../../lib/request-history';
import { RequestHistoryList } from '../RequestHistoryList';

const actions = () => ({
  busyKey: null,
  openAllow: vi.fn(),
  openRevoke: vi.fn(),
  openDuration: vi.fn(),
  openClear: vi.fn(),
});

function renderList(
  requests: Parameters<typeof buildHistoryRows>[0],
  handlers = actions(),
  viewRules?: () => void
) {
  const rows = buildHistoryRows(requests);
  render(
    <RequestHistoryList
      rows={rows}
      getGroupName={() => 'Grupo 1'}
      isSelected={() => false}
      onToggle={vi.fn()}
      actions={handlers}
      getViewRules={() => viewRules}
    />
  );
  return { rows, handlers };
}

const row = () => screen.getByTestId('history-row');

describe('RequestHistoryList', () => {
  it('shows the access in force and offers to remove it', () => {
    const target = request({ access: access('allowed') });
    const { handlers, rows } = renderList([target]);

    expect(within(row()).getByTestId('history-access')).toHaveTextContent('Allowed');
    expect(row()).toHaveTextContent(/Approved by Ana · Mar 1/);

    fireEvent.click(screen.getByRole('button', { name: `Remove access to ${target.domain}` }));
    expect(handlers.openRevoke).toHaveBeenCalledWith(rows[0]);

    fireEvent.click(screen.getByRole('button', { name: `More actions for ${target.domain}` }));
    fireEvent.click(screen.getByRole('menuitem', { name: 'Change duration…' }));
    expect(handlers.openDuration).toHaveBeenCalledWith(rows[0]);
  });

  it('says an expired approval is no longer in force and counts the requests', () => {
    const domain = 'expired.example';
    const { handlers, rows } = renderList([
      request({ domain, access: access('none'), machineHostname: 'pc-01--0a1b2c3d4e5f' }),
      request({ domain, resolvedAt: '2026-02-01T10:00:00.000Z' }),
    ]);

    expect(within(row()).getByTestId('history-access')).toHaveTextContent('No access');
    expect(row()).toHaveTextContent('no longer in force · 2 requests · pc-01');

    fireEvent.click(screen.getByRole('button', { name: `Allow ${domain}` }));
    expect(handlers.openAllow).toHaveBeenCalledWith(rows[0]);
    fireEvent.click(screen.getByRole('button', { name: `More actions for ${domain}` }));
    expect(screen.queryByRole('menuitem', { name: 'Change duration…' })).not.toBeInTheDocument();
  });

  it('shows only the decision when the access is unknown', () => {
    const viewRules = vi.fn();
    const target = request({ status: 'rejected' });
    renderList([target], actions(), viewRules);

    expect(row()).toHaveTextContent('Rejected by Ana');
    expect(screen.queryByTestId('history-access')).not.toBeInTheDocument();
    expect(
      screen.queryByRole('button', { name: /^(Allow|Remove access)/ })
    ).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: `More actions for ${target.domain}` }));
    expect(screen.getAllByRole('menuitem').map((item) => item.textContent)).toEqual([
      'View group rules',
      'Delete from history',
    ]);
    fireEvent.click(screen.getByRole('menuitem', { name: 'View group rules' }));
    expect(viewRules).toHaveBeenCalled();
  });
});
