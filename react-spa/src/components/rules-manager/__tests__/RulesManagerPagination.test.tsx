import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
import { RulesManagerPagination } from '../RulesManagerPagination';

describe('RulesManagerPagination', () => {
  it('renders pagination summary and advances to the next page', () => {
    const onPageChange = vi.fn();

    render(
      <RulesManagerPagination
        viewMode="flat"
        loading={false}
        error={null}
        page={1}
        totalPages={3}
        total={120}
        totalGroups={0}
        visibleGroups={0}
        onPageChange={onPageChange}
      />
    );

    fireEvent.click(screen.getAllByRole('button')[1]);

    expect(screen.getByText('Page 1 of 3')).toBeInTheDocument();
    expect(screen.getByText('Showing 1-50 of 120 rules')).toBeInTheDocument();
    expect(onPageChange).toHaveBeenCalledWith(2);
  });

  it.each([
    ['en', 'Previous page', 'Next page'],
    ['es', 'Página anterior', 'Página siguiente'],
  ] as const)('names its arrow buttons in %s', (locale, previous, next) => {
    render(
      <OpenPathI18nProvider locale={locale}>
        <RulesManagerPagination
          viewMode="flat"
          loading={false}
          error={null}
          page={2}
          totalPages={3}
          total={120}
          totalGroups={0}
          visibleGroups={0}
          onPageChange={vi.fn()}
        />
      </OpenPathI18nProvider>
    );

    expect(screen.getByRole('button', { name: previous })).toBeEnabled();
    expect(screen.getByRole('button', { name: next })).toBeEnabled();
  });
});
