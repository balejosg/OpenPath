import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import type { RequestHistoryActions } from '../../../hooks/useRequestHistoryActions';
import { access, request } from '../../../lib/__tests__/request-history.fixtures';
import { buildHistoryRows } from '../../../lib/request-history';
import { RequestHistoryDialogs } from '../RequestHistoryDialogs';

const [row] = buildHistoryRows([
  request({ domain: 'mail.site.example', access: access('allowed', ['site.example']) }),
]);

function model(overrides: Partial<RequestHistoryActions>): RequestHistoryActions {
  return {
    busyKey: null,
    actionsLoading: false,
    approval: {
      approveModal: { open: false, request: null },
      setApproveModal: vi.fn(),
      openApproveModal: vi.fn(),
      approveScope: 'family',
      setApproveScope: vi.fn(),
      approveUnblock: false,
      setApproveUnblock: vi.fn(),
      approveDuration: '1h',
      setApproveDuration: vi.fn(),
      handleApprove: vi.fn(),
    },
    openAllow: vi.fn(),
    openRevoke: vi.fn(),
    revokeDialog: null,
    setRevokeMode: vi.fn(),
    confirmRevoke: vi.fn(),
    closeRevoke: vi.fn(),
    openDuration: vi.fn(),
    durationDialog: null,
    setDuration: vi.fn(),
    confirmDuration: vi.fn(),
    closeDuration: vi.fn(),
    openClear: vi.fn(),
    clearCount: null,
    confirmClear: vi.fn(),
    closeClear: vi.fn(),
    ...overrides,
  };
}

describe('RequestHistoryDialogs', () => {
  it('names five dependent domains and counts the rest', () => {
    const dependents = Array.from({ length: 7 }, (_, index) => `d${index.toString()}.site.example`);
    render(
      <RequestHistoryDialogs
        actions={model({
          revokeDialog: {
            row,
            rule: 'site.example',
            dependents,
            mode: 'block_host',
          },
        })}
        getGroupName={() => 'Grupo 1'}
      />
    );

    expect(
      screen.getByText(`Also depending on it: ${dependents.slice(0, 5).join(', ')} and 2 more.`)
    ).toBeInTheDocument();
    expect(screen.getByRole('radio', { name: 'Block only mail.site.example' })).toBeChecked();
  });

  it('warns that a new duration reaches everything a broader rule opens', () => {
    const confirmDuration = vi.fn();
    render(
      <RequestHistoryDialogs
        actions={model({
          durationDialog: { row, rule: 'site.example', dependents: [], duration: '2h' },
          confirmDuration,
        })}
        getGroupName={() => 'Grupo 1'}
      />
    );

    expect(
      screen.getByText(/applies to everything the rule site.example opens/)
    ).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Confirm' }));
    expect(confirmDuration).toHaveBeenCalled();
  });

  it('always states what clearing does', () => {
    render(
      <RequestHistoryDialogs actions={model({ clearCount: 1 })} getGroupName={() => 'Grupo 1'} />
    );

    expect(
      screen.getByText(
        '1 history record will be deleted. Access does not change: what is allowed stays allowed.'
      )
    ).toBeInTheDocument();
    expect(screen.getByText('This action cannot be undone.')).toBeInTheDocument();
  });

  it('gives the revoke choices a whole touch target', () => {
    render(
      <RequestHistoryDialogs
        actions={model({
          revokeDialog: { row, rule: 'site.example', dependents: [], mode: 'block_host' },
        })}
        getGroupName={() => 'Grupo 1'}
      />
    );

    for (const radio of screen.getAllByRole('radio')) {
      expect(radio.closest('label')).toHaveClass('touch:min-h-11');
    }
  });
});
