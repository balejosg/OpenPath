import { createRef } from 'react';
import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { DomainRequestsFilters } from '../DomainRequestsFilters';

describe('DomainRequestsFilters', () => {
  it('forwards search and filter changes', () => {
    const onSearchChange = vi.fn();
    const onStatusFilterChange = vi.fn();
    const onSortChange = vi.fn();
    const onSourceFilterChange = vi.fn();
    const onPageSizeChange = vi.fn();
    const onClearSearch = vi.fn();

    render(
      <DomainRequestsFilters
        searchInputRef={createRef<HTMLInputElement>()}
        searchTerm="old"
        statusFilter="all"
        sortBy="pending"
        sourceFilter="all"
        pageSize={20}
        onSearchChange={onSearchChange}
        onStatusFilterChange={onStatusFilterChange}
        onSortChange={onSortChange}
        onSourceFilterChange={onSourceFilterChange}
        onPageSizeChange={onPageSizeChange}
        onClearSearch={onClearSearch}
      />
    );

    fireEvent.change(screen.getByPlaceholderText('Search by domain or computer...'), {
      target: { value: 'example.com' },
    });
    fireEvent.change(screen.getByRole('combobox', { name: 'Filter by status' }), {
      target: { value: 'approved' },
    });
    fireEvent.change(screen.getByRole('combobox', { name: 'Sort requests' }), {
      target: { value: 'oldest' },
    });
    fireEvent.change(screen.getByRole('combobox', { name: 'Filter by source' }), {
      target: { value: 'manual' },
    });
    fireEvent.change(screen.getByRole('combobox', { name: 'Items per page' }), {
      target: { value: '50' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Clear search' }));

    expect(onSearchChange).toHaveBeenCalledWith('example.com');
    expect(onStatusFilterChange).toHaveBeenCalledWith('approved');
    expect(onSortChange).toHaveBeenCalledWith('oldest');
    expect(onSourceFilterChange).toHaveBeenCalledWith('manual');
    expect(onPageSizeChange).toHaveBeenCalledWith(50);
    expect(onClearSearch).toHaveBeenCalled();
  });

  it('renders admin scope tabs with pending counts and group filter', () => {
    const onScopeFilterChange = vi.fn();
    const onGroupFilterChange = vi.fn();

    render(
      <DomainRequestsFilters
        searchInputRef={createRef<HTMLInputElement>()}
        searchTerm=""
        statusFilter="all"
        sortBy="pending"
        sourceFilter="all"
        pageSize={20}
        admin
        scopeFilter="my"
        groupFilter=""
        groupOptions={[
          { value: 'group-1', label: 'My Group' },
          { value: 'group-2', label: 'Other Group' },
        ]}
        myPendingCount={2}
        allPendingCount={5}
        onSearchChange={vi.fn()}
        onStatusFilterChange={vi.fn()}
        onSortChange={vi.fn()}
        onSourceFilterChange={vi.fn()}
        onPageSizeChange={vi.fn()}
        onScopeFilterChange={onScopeFilterChange}
        onGroupFilterChange={onGroupFilterChange}
        onClearSearch={vi.fn()}
      />
    );

    const myButton = screen.getByRole('button', { name: /my groups/i });
    const allButton = screen.getByRole('button', { name: /all groups/i });
    expect(myButton).toHaveAttribute('aria-pressed', 'true');
    expect(myButton).toHaveTextContent('2');
    expect(allButton).toHaveTextContent('5');

    fireEvent.click(allButton);
    expect(onScopeFilterChange).toHaveBeenCalledWith('all');

    fireEvent.change(screen.getByRole('combobox', { name: 'Filter by group' }), {
      target: { value: 'group-1' },
    });
    expect(onGroupFilterChange).toHaveBeenCalledWith('group-1');
  });

  it('offers to clear the search only when there is something to clear, and wraps filters', () => {
    const props = {
      searchInputRef: createRef<HTMLInputElement>(),
      statusFilter: 'all' as const,
      sortBy: 'pending' as const,
      sourceFilter: 'all' as const,
      pageSize: 20,
      onSearchChange: vi.fn(),
      onStatusFilterChange: vi.fn(),
      onSortChange: vi.fn(),
      onSourceFilterChange: vi.fn(),
      onPageSizeChange: vi.fn(),
      onClearSearch: vi.fn(),
    };
    const { rerender } = render(<DomainRequestsFilters {...props} searchTerm="" />);

    expect(screen.queryByRole('button', { name: 'Clear search' })).not.toBeInTheDocument();
    expect(screen.getByRole('combobox', { name: 'Filter by status' }).parentElement).toHaveClass(
      'flex-wrap'
    );

    rerender(<DomainRequestsFilters {...props} searchTerm="x" />);

    expect(screen.getByRole('button', { name: 'Clear search' })).toBeInTheDocument();
  });
});
