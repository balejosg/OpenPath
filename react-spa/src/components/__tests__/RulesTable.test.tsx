import { useState } from 'react';
import { describe, it, expect, vi } from 'vitest';
import { render, screen, fireEvent, waitFor, act } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { RulesTable, Rule } from '../RulesTable';

describe('RulesTable Component', () => {
  const mockRules: Rule[] = [
    {
      id: '1',
      groupId: 'group-1',
      type: 'whitelist',
      value: 'google.com',
      comment: 'Search engine',
      createdAt: '2024-01-15T10:00:00Z',
    },
    {
      id: '2',
      groupId: 'group-1',
      type: 'blocked_subdomain',
      value: 'ads.example.com',
      comment: null,
      createdAt: '2024-01-16T10:00:00Z',
    },
  ];

  const noop = vi.fn();

  it('renders loading state', () => {
    render(<RulesTable rules={[]} loading={true} onDelete={noop} />);
    expect(screen.getByText(/loading/i)).toBeInTheDocument();
  });

  it('renders empty state when no rules', () => {
    render(<RulesTable rules={[]} loading={false} onDelete={noop} />);
    expect(screen.getByText(/no rules configured/i)).toBeInTheDocument();
  });

  it('renders custom empty message', () => {
    render(
      <RulesTable rules={[]} loading={false} onDelete={noop} emptyMessage="Custom empty message" />
    );
    expect(screen.getByText('Custom empty message')).toBeInTheDocument();
  });

  it('renders rules in table', () => {
    render(<RulesTable rules={mockRules} loading={false} onDelete={noop} />);

    expect(screen.getByText('google.com')).toBeInTheDocument();
    expect(screen.getByText('ads.example.com')).toBeInTheDocument();
  });

  it('displays rule type badges', () => {
    render(<RulesTable rules={mockRules} loading={false} onDelete={noop} />);

    expect(screen.getByText('Allowed')).toBeInTheDocument();
    expect(screen.getByText('Blocked subdomain')).toBeInTheDocument();
  });

  it('displays comments when present', () => {
    render(<RulesTable rules={mockRules} loading={false} onDelete={noop} />);

    expect(screen.getByText('Search engine')).toBeInTheDocument();
  });

  it('calls onDelete when delete button is clicked', () => {
    const handleDelete = vi.fn();
    render(<RulesTable rules={mockRules} loading={false} onDelete={handleDelete} />);

    const deleteButtons = screen.getAllByTitle('Delete');
    fireEvent.click(deleteButtons[0]);

    expect(handleDelete).toHaveBeenCalledWith(mockRules[0]);
  });

  it('shows edit button when onSave is provided', () => {
    const handleSave = vi.fn().mockResolvedValue(true);
    render(<RulesTable rules={mockRules} loading={false} onDelete={noop} onSave={handleSave} />);

    const editButtons = screen.getAllByTestId('edit-button');
    expect(editButtons).toHaveLength(2);
  });

  it('does not show edit button when onSave is not provided', () => {
    render(<RulesTable rules={mockRules} loading={false} onDelete={noop} />);

    expect(screen.queryByTestId('edit-button')).not.toBeInTheDocument();
  });

  describe('Selection functionality', () => {
    it('renders checkboxes when selection props are provided', () => {
      const selectedIds = new Set<string>();
      render(
        <RulesTable
          rules={mockRules}
          loading={false}
          onDelete={noop}
          selectedIds={selectedIds}
          onToggleSelection={noop}
          onToggleSelectAll={noop}
          isAllSelected={false}
          hasSelection={false}
        />
      );

      // Should have select all button + 2 row checkboxes
      const selectButtons = screen.getAllByTitle(/select/i);
      expect(selectButtons.length).toBeGreaterThanOrEqual(2);
    });

    it('calls onToggleSelection when row checkbox is clicked', () => {
      const selectedIds = new Set<string>();
      const handleToggleSelection = vi.fn();
      render(
        <RulesTable
          rules={mockRules}
          loading={false}
          onDelete={noop}
          selectedIds={selectedIds}
          onToggleSelection={handleToggleSelection}
          onToggleSelectAll={noop}
          isAllSelected={false}
          hasSelection={false}
        />
      );

      const selectButtons = screen.getAllByTitle('Select');
      fireEvent.click(selectButtons[0]);

      expect(handleToggleSelection).toHaveBeenCalledWith('1');
    });

    it('calls onToggleSelectAll when header checkbox is clicked', () => {
      const selectedIds = new Set<string>();
      const handleToggleSelectAll = vi.fn();
      render(
        <RulesTable
          rules={mockRules}
          loading={false}
          onDelete={noop}
          selectedIds={selectedIds}
          onToggleSelection={noop}
          onToggleSelectAll={handleToggleSelectAll}
          isAllSelected={false}
          hasSelection={false}
        />
      );

      const selectAllButton = screen.getByTitle('Select all');
      fireEvent.click(selectAllButton);

      expect(handleToggleSelectAll).toHaveBeenCalled();
    });

    it('highlights selected rows', () => {
      const selectedIds = new Set(['1']);
      render(
        <RulesTable
          rules={mockRules}
          loading={false}
          onDelete={noop}
          selectedIds={selectedIds}
          onToggleSelection={noop}
          onToggleSelectAll={noop}
          isAllSelected={false}
          hasSelection={true}
        />
      );

      // Check that Deselect button appears for selected row
      expect(screen.getByTitle('Deselect')).toBeInTheDocument();
    });

    it('does not render checkboxes when selection props are not provided', () => {
      render(<RulesTable rules={mockRules} loading={false} onDelete={noop} />);

      expect(screen.queryByTitle('Select all')).not.toBeInTheDocument();
      expect(screen.queryByTitle('Select')).not.toBeInTheDocument();
    });
  });

  describe('Column Sorting', () => {
    const sortableRules: Rule[] = [
      {
        id: '1',
        groupId: 'group-1',
        type: 'whitelist',
        value: 'banana.com',
        comment: null,
        createdAt: '2024-01-15T10:00:00Z',
      },
      {
        id: '2',
        groupId: 'group-1',
        type: 'blocked_subdomain',
        value: 'apple.com',
        comment: null,
        createdAt: '2024-01-20T10:00:00Z',
      },
      {
        id: '3',
        groupId: 'group-1',
        type: 'blocked_path',
        value: 'cherry.com',
        comment: null,
        createdAt: '2024-01-10T10:00:00Z',
      },
    ];

    it('renders sortable column headers with sort icons', () => {
      render(<RulesTable rules={sortableRules} loading={false} onDelete={noop} />);

      expect(screen.getByTestId('sort-value')).toBeInTheDocument();
      expect(screen.getByTestId('sort-type')).toBeInTheDocument();
      expect(screen.getByTestId('sort-createdAt')).toBeInTheDocument();
    });

    it('sorts by value ascending when clicking value header', () => {
      render(<RulesTable rules={sortableRules} loading={false} onDelete={noop} />);

      const sortButton = screen.getByTestId('sort-value');
      fireEvent.click(sortButton);

      const rows = screen.getAllByRole('row');
      // Header row + 3 data rows
      expect(rows).toHaveLength(4);

      // Check order: apple, banana, cherry (ascending)
      const cells = screen.getAllByText(/\.com$/);
      expect(cells[0]).toHaveTextContent('apple.com');
      expect(cells[1]).toHaveTextContent('banana.com');
      expect(cells[2]).toHaveTextContent('cherry.com');
    });

    it('sorts by value descending when clicking value header twice', () => {
      render(<RulesTable rules={sortableRules} loading={false} onDelete={noop} />);

      const sortButton = screen.getByTestId('sort-value');
      fireEvent.click(sortButton); // asc
      fireEvent.click(sortButton); // desc

      const cells = screen.getAllByText(/\.com$/);
      expect(cells[0]).toHaveTextContent('cherry.com');
      expect(cells[1]).toHaveTextContent('banana.com');
      expect(cells[2]).toHaveTextContent('apple.com');
    });

    it('clears sort when clicking header three times', () => {
      render(<RulesTable rules={sortableRules} loading={false} onDelete={noop} />);

      const sortButton = screen.getByTestId('sort-value');
      fireEvent.click(sortButton); // asc
      fireEvent.click(sortButton); // desc
      fireEvent.click(sortButton); // clear

      // Should return to original order: banana, apple, cherry
      const cells = screen.getAllByText(/\.com$/);
      expect(cells[0]).toHaveTextContent('banana.com');
      expect(cells[1]).toHaveTextContent('apple.com');
      expect(cells[2]).toHaveTextContent('cherry.com');
    });

    it('sorts by type', () => {
      render(<RulesTable rules={sortableRules} loading={false} onDelete={noop} />);

      const sortButton = screen.getByTestId('sort-type');
      fireEvent.click(sortButton);

      // Types in order: blocked_path, blocked_subdomain, whitelist
      const cells = screen.getAllByText(/\.com$/);
      expect(cells[0]).toHaveTextContent('cherry.com'); // blocked_path
      expect(cells[1]).toHaveTextContent('apple.com'); // blocked_subdomain
      expect(cells[2]).toHaveTextContent('banana.com'); // whitelist
    });

    it('sorts by date ascending', () => {
      render(<RulesTable rules={sortableRules} loading={false} onDelete={noop} />);

      const sortButton = screen.getByTestId('sort-createdAt');
      fireEvent.click(sortButton);

      // Oldest first: cherry (Jan 10), banana (Jan 15), apple (Jan 20)
      const cells = screen.getAllByText(/\.com$/);
      expect(cells[0]).toHaveTextContent('cherry.com');
      expect(cells[1]).toHaveTextContent('banana.com');
      expect(cells[2]).toHaveTextContent('apple.com');
    });

    it('sorts by date descending', () => {
      render(<RulesTable rules={sortableRules} loading={false} onDelete={noop} />);

      const sortButton = screen.getByTestId('sort-createdAt');
      fireEvent.click(sortButton); // asc
      fireEvent.click(sortButton); // desc

      // Newest first: apple (Jan 20), banana (Jan 15), cherry (Jan 10)
      const cells = screen.getAllByText(/\.com$/);
      expect(cells[0]).toHaveTextContent('apple.com');
      expect(cells[1]).toHaveTextContent('banana.com');
      expect(cells[2]).toHaveTextContent('cherry.com');
    });

    it('changes sort field when clicking different header', () => {
      render(<RulesTable rules={sortableRules} loading={false} onDelete={noop} />);

      // Sort by value first
      fireEvent.click(screen.getByTestId('sort-value'));

      // Then sort by type
      fireEvent.click(screen.getByTestId('sort-type'));

      // Should be sorted by type ascending
      const cells = screen.getAllByText(/\.com$/);
      expect(cells[0]).toHaveTextContent('cherry.com'); // blocked_path
    });
  });

  describe('Inline Editing', () => {
    const editableRules: Rule[] = [
      {
        id: '1',
        groupId: 'group-1',
        type: 'whitelist',
        value: 'google.com',
        comment: 'Search engine',
        createdAt: '2024-01-15T10:00:00Z',
      },
      {
        id: '2',
        groupId: 'group-1',
        type: 'blocked_subdomain',
        value: 'ads.example.com',
        comment: null,
        createdAt: '2024-01-16T10:00:00Z',
      },
    ];

    it('shows edit button when onSave is provided', () => {
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      expect(editButtons).toHaveLength(2);
    });

    it('does not show edit button when onSave is not provided', () => {
      render(<RulesTable rules={editableRules} loading={false} onDelete={noop} />);

      expect(screen.queryByTestId('edit-button')).not.toBeInTheDocument();
    });

    it('enters edit mode when clicking edit button', () => {
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      expect(screen.getByTestId('edit-value-input')).toBeInTheDocument();
      expect(screen.getByTestId('edit-comment-input')).toBeInTheDocument();
      expect(screen.getByTestId('save-edit-button')).toBeInTheDocument();
      expect(screen.getByTestId('cancel-edit-button')).toBeInTheDocument();
    });

    it('enters edit mode when clicking on value text', () => {
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const valueCell = screen.getByText('google.com');
      fireEvent.click(valueCell);

      expect(screen.getByTestId('edit-value-input')).toBeInTheDocument();
    });

    it('populates edit inputs with current values', () => {
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      const valueInput = screen.getByTestId('edit-value-input');
      const commentInput = screen.getByTestId('edit-comment-input');

      expect((valueInput as HTMLInputElement).value).toBe('google.com');
      expect((commentInput as HTMLInputElement).value).toBe('Search engine');
    });

    it('cancels edit when clicking cancel button', () => {
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      expect(screen.getByTestId('edit-value-input')).toBeInTheDocument();

      const cancelButton = screen.getByTestId('cancel-edit-button');
      fireEvent.click(cancelButton);

      expect(screen.queryByTestId('edit-value-input')).not.toBeInTheDocument();
    });

    it('cancels edit when pressing Escape key', async () => {
      const user = userEvent.setup();
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      expect(screen.getByTestId('edit-value-input')).toBeInTheDocument();

      await user.keyboard('{Escape}');

      expect(screen.queryByTestId('edit-value-input')).not.toBeInTheDocument();
    });

    it('calls onSave with updated value when saving', async () => {
      const user = userEvent.setup();
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      const valueInput = screen.getByTestId('edit-value-input');
      await user.clear(valueInput);
      await user.type(valueInput, 'newdomain.com');

      const saveButton = screen.getByTestId('save-edit-button');
      fireEvent.click(saveButton);

      await waitFor(() => {
        expect(handleSave).toHaveBeenCalledWith('1', {
          value: 'newdomain.com',
          comment: undefined,
        });
      });
    });

    it('calls onSave with updated comment when saving', async () => {
      const user = userEvent.setup();
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      const commentInput = screen.getByTestId('edit-comment-input');
      await user.clear(commentInput);
      await user.type(commentInput, 'Updated comment');

      const saveButton = screen.getByTestId('save-edit-button');
      fireEvent.click(saveButton);

      await waitFor(() => {
        expect(handleSave).toHaveBeenCalledWith('1', {
          value: undefined,
          comment: 'Updated comment',
        });
      });
    });

    it('saves when pressing Enter key', async () => {
      const user = userEvent.setup();
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      const valueInput = screen.getByTestId('edit-value-input');
      await user.clear(valueInput);
      await user.type(valueInput, 'newdomain.com');
      await user.keyboard('{Enter}');

      await waitFor(() => {
        expect(handleSave).toHaveBeenCalled();
      });
    });

    it('disables save button when value is empty', async () => {
      const user = userEvent.setup();
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      const valueInput = screen.getByTestId('edit-value-input');
      await user.clear(valueInput);

      const saveButton = screen.getByTestId('save-edit-button');
      expect(saveButton).toBeDisabled();
    });

    it('exits edit mode without calling onSave when nothing changed', async () => {
      const user = userEvent.setup();
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      // Press Enter without making changes
      await user.keyboard('{Enter}');

      expect(handleSave).not.toHaveBeenCalled();
      expect(screen.queryByTestId('edit-value-input')).not.toBeInTheDocument();
    });

    it('applies amber background to row in edit mode', () => {
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      const rows = screen.getAllByRole('row');
      // First row is header, second is the one we're editing
      expect(rows[1]).toHaveClass('bg-amber-50');
    });

    it('disables selection checkbox while editing', () => {
      const handleSave = vi.fn().mockResolvedValue(true);
      const selectedIds = new Set<string>();
      render(
        <RulesTable
          rules={editableRules}
          loading={false}
          onDelete={noop}
          onSave={handleSave}
          selectedIds={selectedIds}
          onToggleSelection={noop}
          onToggleSelectAll={noop}
          isAllSelected={false}
          hasSelection={false}
        />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      // The checkbox in the editing row should be disabled
      const selectButtons = screen.getAllByTitle(/select/i);
      expect(selectButtons[1]).toBeDisabled(); // First is select all, second is the row checkbox
    });

    it('exits edit mode after successful save', async () => {
      const user = userEvent.setup();
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      const valueInput = screen.getByTestId('edit-value-input');
      await user.clear(valueInput);
      await user.type(valueInput, 'newdomain.com');

      const saveButton = screen.getByTestId('save-edit-button');
      fireEvent.click(saveButton);

      await waitFor(() => {
        expect(screen.queryByTestId('edit-value-input')).not.toBeInTheDocument();
      });
    });

    it('stays in edit mode after failed save', async () => {
      const user = userEvent.setup();
      const handleSave = vi.fn().mockResolvedValue(false);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      const valueInput = screen.getByTestId('edit-value-input');
      await user.clear(valueInput);
      await user.type(valueInput, 'newdomain.com');

      const saveButton = screen.getByTestId('save-edit-button');
      fireEvent.click(saveButton);

      await waitFor(() => {
        expect(handleSave).toHaveBeenCalled();
      });

      // Should still be in edit mode after failed save
      expect(screen.getByTestId('edit-value-input')).toBeInTheDocument();
    });

    it('clears comment when saving empty comment', async () => {
      const user = userEvent.setup();
      const handleSave = vi.fn().mockResolvedValue(true);
      render(
        <RulesTable rules={editableRules} loading={false} onDelete={noop} onSave={handleSave} />
      );

      const editButtons = screen.getAllByTestId('edit-button');
      fireEvent.click(editButtons[0]);

      const commentInput = screen.getByTestId('edit-comment-input');
      await user.clear(commentInput);

      const saveButton = screen.getByTestId('save-edit-button');
      fireEvent.click(saveButton);

      await waitFor(() => {
        expect(handleSave).toHaveBeenCalledWith('1', {
          value: undefined,
          comment: null,
        });
      });
    });
  });

  describe('Card layout', () => {
    const cardRules: Rule[] = [
      { ...mockRules[0], value: 'zulu.org' },
      { ...mockRules[1], value: 'alpha.org', comment: 'Asked by the science department' },
    ];
    const renderCards = (overrides: Partial<React.ComponentProps<typeof RulesTable>> = {}) =>
      render(
        <RulesTable
          rules={cardRules}
          loading={false}
          onDelete={noop}
          onSave={vi.fn().mockResolvedValue(true)}
          selectedIds={new Set<string>()}
          onToggleSelection={noop}
          onToggleSelectAll={noop}
          {...overrides}
        />
      );

    it('keeps table roles and labels each cell of the card', () => {
      renderCards();

      expect(screen.getByRole('table')).toHaveClass('card-table');
      expect(screen.getByRole('table')).toHaveAttribute('role', 'table');
      expect(screen.getAllByRole('rowgroup')).toHaveLength(2);
      for (const row of screen.getAllByRole('row')) expect(row).toHaveAttribute('role', 'row');
      const cells = screen.getAllByRole('row')[1].querySelectorAll('td');
      for (const cell of cells) expect(cell).toHaveAttribute('role', 'cell');
      expect(Array.from(cells, (cell) => cell.dataset.label)).toEqual([
        undefined,
        'Value',
        'Type',
        'Comment',
        'Date',
        undefined,
      ]);
    });

    it('keeps the comment on the card, with its full text as title', () => {
      renderCards();

      const comment = screen.getByText('Asked by the science department');
      expect(comment.closest('td')).not.toHaveClass('hidden');
      expect(comment.closest('[title]')).toHaveAttribute(
        'title',
        'Asked by the science department\nClick to edit'
      );
    });

    it('starts editing from the keyboard, on the value and on an empty comment', async () => {
      const user = userEvent.setup();
      renderCards();

      screen.getByRole('button', { name: 'zulu.org' }).focus();
      await user.keyboard('{Enter}');
      expect(screen.getByTestId('edit-value-input')).toHaveValue('zulu.org');

      await user.keyboard('{Escape}');
      screen.getByRole('button', { name: 'Search engine' }).focus();
      await user.keyboard('{Enter}');
      expect(screen.getByTestId('edit-comment-input')).toHaveValue('Search engine');
    });

    it('offers no edit button on the text of a read-only table', () => {
      render(<RulesTable rules={cardRules} loading={false} onDelete={noop} readOnly />);

      expect(screen.queryByRole('button', { name: 'zulu.org' })).not.toBeInTheDocument();
    });

    it('sorts and selects all from the controls above the cards', async () => {
      const user = userEvent.setup();
      const handleToggleSelectAll = vi.fn();
      renderCards({ onToggleSelectAll: handleToggleSelectAll });

      await user.selectOptions(screen.getByRole('combobox', { name: 'Sort by' }), 'value:asc');
      expect(screen.getAllByRole('row')[1]).toHaveTextContent('alpha.org');

      await user.click(screen.getByText('Select all'));
      expect(handleToggleSelectAll).toHaveBeenCalled();
    });
  });

  describe('Focus around editing', () => {
    const rules: Rule[] = [{ ...mockRules[0], value: 'zulu.org', comment: 'Old note' }];
    const renderEditable = () =>
      render(
        <RulesTable
          rules={rules}
          loading={false}
          onDelete={noop}
          onSave={vi.fn().mockResolvedValue(true)}
        />
      );
    const fields = [
      { field: 'value', name: 'zulu.org', input: 'edit-value-input' },
      { field: 'comment', name: 'Old note', input: 'edit-comment-input' },
    ];
    const closings = ['{Enter}', '{Escape}', 'save-edit-button', 'cancel-edit-button'];

    it.each(fields)('edits the $field that was activated', async ({ name, input }) => {
      const user = userEvent.setup();
      renderEditable();

      await user.click(screen.getByRole('button', { name }));

      expect(screen.getByTestId(input)).toHaveFocus();
    });

    it.each(fields.flatMap((entry) => closings.map((closing) => ({ ...entry, closing }))))(
      'returns to the $field after $closing',
      async ({ name, closing }) => {
        const user = userEvent.setup();
        renderEditable();

        screen.getByRole('button', { name }).focus();
        await user.keyboard('{Enter}');
        if (closing.startsWith('{')) await user.keyboard(closing);
        else await user.click(screen.getByTestId(closing));

        expect(screen.getByRole('button', { name })).toHaveFocus();
      }
    );

    it('edits the value from the pencil and returns to the pencil', async () => {
      const user = userEvent.setup();
      renderEditable();

      await user.click(screen.getByTestId('edit-button'));
      expect(screen.getByTestId('edit-value-input')).toHaveFocus();
      await user.keyboard('{Escape}');

      expect(screen.getByTestId('edit-button')).toHaveFocus();
    });

    /** Saving reloads the list, as the rules page does: the rows are built again. */
    function ReloadingTable({ afterSave }: { afterSave: Rule[] }) {
      const [list, setList] = useState({ loading: false, rules });
      return (
        <>
          <RulesTable
            rules={list.rules}
            loading={list.loading}
            onDelete={noop}
            onSave={async () => {
              setList({ loading: true, rules });
              await new Promise((resolve) => setTimeout(resolve, 0));
              setList({ loading: false, rules: afterSave });
              return true;
            }}
          />
          <button type="button" onClick={() => setList({ loading: false, rules })}>
            Show all
          </button>
        </>
      );
    }

    it('returns to the field after a save that reloads the list', async () => {
      const user = userEvent.setup();
      render(<ReloadingTable afterSave={[{ ...rules[0], comment: 'New note' }]} />);

      await user.click(screen.getByRole('button', { name: 'Old note' }));
      await user.clear(screen.getByTestId('edit-comment-input'));
      await user.type(screen.getByTestId('edit-comment-input'), 'New note{Enter}');

      await waitFor(() => {
        expect(screen.getByRole('button', { name: 'New note' })).toHaveFocus();
      });
    });

    it('leaves focus alone when the saved row left the list, also if it comes back', async () => {
      const user = userEvent.setup();
      render(<ReloadingTable afterSave={[mockRules[1]]} />);

      await user.click(screen.getByRole('button', { name: 'zulu.org' }));
      await user.type(screen.getByTestId('edit-value-input'), 'x{Enter}');
      await screen.findByText('ads.example.com');
      await waitFor(() => {
        expect(screen.queryByTestId('edit-value-input')).not.toBeInTheDocument();
      });
      expect(document.body).toHaveFocus();

      await user.click(screen.getByRole('button', { name: 'Show all' }));
      expect(screen.getByRole('button', { name: 'Show all' })).toHaveFocus();
    });

    it('keeps the editor of another row when a save ends', async () => {
      const user = userEvent.setup();
      const both = [rules[0], mockRules[1]];
      let finishSave: () => void = noop;

      function SlowSavingTable() {
        const [list, setList] = useState({ loading: false, rules: both });
        return (
          <RulesTable
            rules={list.rules}
            loading={list.loading}
            onDelete={noop}
            onSave={async () => {
              await new Promise<void>((resolve) => {
                finishSave = resolve;
              });
              setList({ loading: true, rules: both });
              await new Promise((resolve) => setTimeout(resolve, 0));
              setList({
                loading: false,
                rules: [{ ...rules[0], value: 'zulu.orgx' }, mockRules[1]],
              });
              return true;
            }}
          />
        );
      }
      render(<SlowSavingTable />);

      await user.click(screen.getByRole('button', { name: 'zulu.org' }));
      await user.type(screen.getByTestId('edit-value-input'), 'x{Enter}');
      await user.click(screen.getByRole('button', { name: 'ads.example.com' }));
      await user.type(screen.getByTestId('edit-value-input'), 'y');
      await act(async () => {
        finishSave();
        await new Promise((resolve) => setTimeout(resolve, 10));
      });

      expect(screen.getByRole('button', { name: 'zulu.orgx' })).toBeInTheDocument();
      expect(screen.getByTestId('edit-value-input')).toHaveValue('ads.example.comy');
      expect(screen.getByTestId('edit-value-input')).toHaveFocus();
    });
  });

  it('gives the edit hint of a comment apart from its name', () => {
    render(
      <RulesTable
        rules={mockRules}
        loading={false}
        onDelete={noop}
        onSave={vi.fn().mockResolvedValue(true)}
      />
    );

    const comment = screen.getByRole('button', { name: 'Search engine' });
    expect(comment).toHaveAttribute('title', 'Search engine\nClick to edit');
    expect(comment).toHaveAccessibleDescription('Click to edit');
  });
});
