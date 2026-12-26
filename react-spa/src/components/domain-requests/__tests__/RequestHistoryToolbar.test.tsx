import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { request } from '../../../lib/__tests__/request-history.fixtures';
import { buildHistoryRows } from '../../../lib/request-history';
import { RequestHistoryToolbar } from '../RequestHistoryToolbar';

const domain = 'twice.example';
const rows = buildHistoryRows([request({ domain }), request({ domain }), request()]);
const selection = {
  rows: [] as typeof rows,
  isSelected: () => false,
  allPageSelected: false,
  toggle: vi.fn(),
  togglePage: vi.fn(),
  clear: vi.fn(),
};

describe('RequestHistoryToolbar', () => {
  it('clears the whole history, or the filtered requests when there are filters', () => {
    const onClear = vi.fn();
    const { rerender } = render(
      <RequestHistoryToolbar
        list={{ filteredRows: rows, isFiltered: false, selection }}
        onClear={onClear}
      />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Clear history…' }));
    expect(onClear).toHaveBeenLastCalledWith(rows);

    rerender(
      <RequestHistoryToolbar
        list={{ filteredRows: rows, isFiltered: true, selection }}
        onClear={onClear}
      />
    );
    expect(screen.getByRole('button', { name: 'Delete the 3 filtered…' })).toBeInTheDocument();
  });

  it('shows how many rows are selected and acts on them', () => {
    const onClear = vi.fn();
    const selected = rows.slice(0, 1);
    render(
      <RequestHistoryToolbar
        list={{
          filteredRows: rows,
          isFiltered: false,
          selection: { ...selection, rows: selected },
        }}
        onClear={onClear}
      />
    );

    expect(screen.getByText('Selected: 1')).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Delete selection…' }));
    expect(onClear).toHaveBeenCalledWith(selected);
    fireEvent.click(screen.getByRole('button', { name: 'Clear selection' }));
    expect(selection.clear).toHaveBeenCalled();
  });
});
