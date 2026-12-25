import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';

import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
import { GroupsFilterBar } from '../GroupsFilterBar';

describe('GroupsFilterBar', () => {
  it('forwards search text and status choice in Spanish', () => {
    const onSearchChange = vi.fn();
    const onStatusChange = vi.fn();
    render(
      <OpenPathI18nProvider locale="es">
        <GroupsFilterBar
          search=""
          status="all"
          onSearchChange={onSearchChange}
          onStatusChange={onStatusChange}
        />
      </OpenPathI18nProvider>
    );

    fireEvent.change(screen.getByRole('searchbox', { name: 'Buscar grupos' }), {
      target: { value: 'eso' },
    });
    expect(onSearchChange).toHaveBeenCalledWith('eso');

    expect(screen.getByRole('button', { name: 'Todos' })).toHaveAttribute('aria-pressed', 'true');
    fireEvent.click(screen.getByRole('button', { name: 'Activos' }));
    expect(onStatusChange).toHaveBeenCalledWith('Active');
    fireEvent.click(screen.getByRole('button', { name: 'Inactivos' }));
    expect(onStatusChange).toHaveBeenCalledWith('Inactive');
  });
});
