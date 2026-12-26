import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
import { RulesCardControls } from '../RulesCardControls';

describe('RulesCardControls', () => {
  it('shows only below md and renders nothing without controls', () => {
    const { container } = render(<RulesCardControls />);
    expect(container.firstChild).toBeNull();

    const { container: withSelection } = render(
      <RulesCardControls selection={{ onToggleSelectAll: vi.fn() }} />
    );
    expect(withSelection.firstChild).toHaveClass('md:hidden');
  });

  it('toggles the whole selection, naming the current action', () => {
    const onToggleSelectAll = vi.fn();
    const { rerender } = render(<RulesCardControls selection={{ onToggleSelectAll }} />);

    fireEvent.click(screen.getByRole('button', { name: 'Select all' }));
    rerender(<RulesCardControls selection={{ onToggleSelectAll, isAllSelected: true }} />);

    expect(screen.getByRole('button', { name: 'Deselect all' })).toBeInTheDocument();
    expect(onToggleSelectAll).toHaveBeenCalledTimes(1);
  });

  it('offers every sort of the table header, and none', () => {
    const onSortChange = vi.fn();
    render(<RulesCardControls sort={{ sortConfig: null, onSortChange }} />);
    const select = screen.getByRole('combobox', { name: 'Sort by' });

    expect(screen.getAllByRole('option').map((option) => option.textContent)).toEqual([
      'Default order',
      'Value, ascending',
      'Value, descending',
      'Type, ascending',
      'Type, descending',
      'Date, ascending',
      'Date, descending',
    ]);
    fireEvent.change(select, { target: { value: 'createdAt:desc' } });
    expect(onSortChange).toHaveBeenLastCalledWith({ field: 'createdAt', direction: 'desc' });
  });

  it('shows the active sort and clears it, in Spanish too', () => {
    const onSortChange = vi.fn();
    render(
      <OpenPathI18nProvider locale="es">
        <RulesCardControls
          sort={{ sortConfig: { field: 'type', direction: 'asc' }, onSortChange }}
        />
      </OpenPathI18nProvider>
    );
    const select = screen.getByRole('combobox', { name: 'Ordenar por' });

    expect(select).toHaveValue('type:asc');
    fireEvent.change(select, { target: { value: '' } });
    expect(onSortChange).toHaveBeenLastCalledWith(null);
  });
});
