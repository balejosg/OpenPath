import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { CreateGroupModal } from '../CreateGroupModal';

describe('CreateGroupModal', () => {
  it('forwards field changes and create action', () => {
    const onNameChange = vi.fn();
    const onCreate = vi.fn();

    render(
      <CreateGroupModal
        isOpen
        saving={false}
        name=""
        error="El nombre es obligatorio"
        onClose={vi.fn()}
        onNameChange={onNameChange}
        onCreate={onCreate}
      />
    );

    expect(screen.queryByText(/slug/i)).not.toBeInTheDocument();
    fireEvent.change(screen.getByLabelText('Name'), {
      target: { value: 'Grupo Aula 1º' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Create Group' }));

    expect(onNameChange).toHaveBeenCalledWith('Grupo Aula 1º');
    expect(onCreate).toHaveBeenCalled();
    expect(screen.getByText('El nombre es obligatorio')).toBeInTheDocument();
  });
});
