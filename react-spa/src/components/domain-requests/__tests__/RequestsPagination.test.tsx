import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { RequestsPagination } from '../RequestsPagination';

const pagination = {
  currentPage: 1,
  totalPages: 2,
  totalItems: 3,
  visibleStart: 1,
  visibleEnd: 2,
};

describe('RequestsPagination', () => {
  it('moves forward and does not go before the first page', () => {
    const onChangePage = vi.fn<(updater: (page: number) => number) => void>();
    render(<RequestsPagination pagination={{ ...pagination, onChangePage }} />);

    expect(screen.getByRole('button', { name: 'Previous' })).toBeDisabled();
    fireEvent.click(screen.getByRole('button', { name: 'Next' }));

    expect(onChangePage.mock.calls[0]?.[0](1)).toBe(2);
  });

  it('shows nothing without items', () => {
    const { container } = render(
      <RequestsPagination pagination={{ ...pagination, totalItems: 0, onChangePage: vi.fn() }} />
    );

    expect(container).toBeEmptyDOMElement();
  });
});
