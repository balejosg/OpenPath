import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';

import DeleteClassroomDialog, { type DeleteClassroomDialogProps } from '../DeleteClassroomDialog';

function setup(overrides: Partial<DeleteClassroomDialogProps> = {}) {
  const props: DeleteClassroomDialogProps = {
    isOpen: true,
    classroomName: 'Laboratorio Norte',
    machineCount: 0,
    isAdmin: true,
    deleting: false,
    bulkAction: null,
    errorMessage: null,
    onClose: vi.fn(),
    onDelete: vi.fn(),
    onDecommissionAll: vi.fn(),
    onForgetAll: vi.fn(),
    ...overrides,
  };
  render(<DeleteClassroomDialog {...props} />);
  return props;
}

describe('DeleteClassroomDialog', () => {
  it('shows the plain delete confirmation for an empty classroom', () => {
    const props = setup();

    expect(screen.getByText('Delete classroom')).toBeInTheDocument();
    expect(screen.getByText('Delete Laboratorio Norte?')).toBeInTheDocument();
    expect(screen.queryByText(/Uninstall OpenPath from/i)).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: 'Delete' }));
    expect(props.onDelete).toHaveBeenCalledTimes(1);
  });

  it('offers bulk removal instead of delete for an administrator with machines', () => {
    const props = setup({
      machineCount: 2,
      errorMessage: 'Could not delete the classroom.',
    });

    expect(
      screen.getByText(
        /This classroom has 2 computers\. Remove them before deleting the classroom\./
      )
    ).toBeInTheDocument();
    expect(screen.getByRole('alert')).toHaveTextContent('Could not delete the classroom.');
    expect(screen.queryByRole('button', { name: 'Delete' })).not.toBeInTheDocument();

    fireEvent.click(
      screen.getByRole('button', { name: 'Uninstall OpenPath from the 2 computers' })
    );
    expect(props.onDecommissionAll).toHaveBeenCalledTimes(1);

    fireEvent.click(
      screen.getByRole('button', { name: 'Remove the 2 computers without uninstalling' })
    );
    expect(props.onForgetAll).toHaveBeenCalledTimes(1);
  });

  it('tells a teacher that an administrator must remove the machines first', () => {
    const props = setup({ machineCount: 3, isAdmin: false });

    expect(
      screen.getByText(
        /An administrator must remove the 3 computers before this classroom can be deleted\./
      )
    ).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Delete' })).not.toBeInTheDocument();
    expect(
      screen.queryByRole('button', { name: /Uninstall OpenPath from/i })
    ).not.toBeInTheDocument();
    expect(
      screen.queryByRole('button', { name: /Remove without uninstalling/i })
    ).not.toBeInTheDocument();

    fireEvent.click(screen.getByText('Close'));
    expect(props.onClose).toHaveBeenCalledTimes(1);
  });
});
