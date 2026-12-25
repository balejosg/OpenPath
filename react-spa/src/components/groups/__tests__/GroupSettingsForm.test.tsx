import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { GroupSettingsForm } from '../GroupSettingsForm';

function renderForm(overrides = {}) {
  const props = {
    saving: false,
    slug: 'grupo-1',
    description: 'Grupo 1',
    status: 'Active' as const,
    visibility: 'private' as const,
    error: null,
    onDescriptionChange: vi.fn(),
    onStatusChange: vi.fn(),
    onVisibilityChange: vi.fn(),
    onSave: vi.fn(),
    onCancel: vi.fn(),
    ...overrides,
  };
  render(<GroupSettingsForm {...props} />);
  return props;
}

describe('GroupSettingsForm', () => {
  it('edits fields and triggers save/cancel', () => {
    const props = renderForm();

    fireEvent.change(screen.getByRole('textbox'), { target: { value: 'new desc' } });
    fireEvent.click(screen.getByRole('button', { name: 'Inactive' }));
    fireEvent.click(screen.getByRole('button', { name: 'Public' }));
    fireEvent.click(screen.getByRole('button', { name: 'Save changes' }));
    fireEvent.click(screen.getByRole('button', { name: 'Cancel' }));

    expect(props.onDescriptionChange).toHaveBeenCalledWith('new desc');
    expect(props.onStatusChange).toHaveBeenCalledWith('Inactive');
    expect(props.onVisibilityChange).toHaveBeenCalledWith('instance_public');
    expect(props.onSave).toHaveBeenCalled();
    expect(props.onCancel).toHaveBeenCalled();
  });

  it('tells the editable display name apart from the technical identifier', () => {
    renderForm();

    expect(screen.getByLabelText('Display name')).toHaveValue('Grupo 1');
    expect(screen.getByLabelText('Display name')).toHaveAccessibleDescription(
      /technical identifier stays the same/i
    );
    expect(
      screen.getByText('Technical identifier (cannot be changed): grupo-1')
    ).toBeInTheDocument();
  });

  it('shows the error and disables the buttons while saving', () => {
    renderForm({ saving: true, error: 'Boom' });
    expect(screen.getByText('Boom')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: /Save changes/i })).toBeDisabled();
    expect(screen.getByRole('button', { name: /Cancel/i })).toBeDisabled();
  });

  it('omits the slug hint when slug is not provided', () => {
    renderForm({ slug: undefined });
    expect(
      screen.queryByText(/Technical identifier \(cannot be changed\)/)
    ).not.toBeInTheDocument();
  });

  it('activates and privatizes the group from an inactive/public starting state', () => {
    const props = renderForm({ status: 'Inactive', visibility: 'instance_public' });

    const activeButton = screen.getByRole('button', { name: 'Active' });
    const privateButton = screen.getByRole('button', { name: 'Private' });

    fireEvent.click(activeButton);
    fireEvent.click(privateButton);

    expect(props.onStatusChange).toHaveBeenCalledWith('Active');
    expect(props.onVisibilityChange).toHaveBeenCalledWith('private');
    expect(activeButton.className).not.toContain('bg-green-50');
    expect(privateButton.className).not.toContain('bg-slate-100');
  });

  it('does not offer deletion to users who did not create the group', () => {
    renderForm({
      deletion: { kind: 'ready', canDelete: false, usages: [] },
      onDelete: vi.fn(),
    });

    expect(screen.queryByTestId('group-delete-section')).not.toBeInTheDocument();
  });

  it('asks for confirmation before deleting an unused group', () => {
    const onDelete = vi.fn();
    renderForm({ deletion: { kind: 'ready', canDelete: true, usages: [] }, onDelete });

    fireEvent.click(screen.getByRole('button', { name: 'Delete group' }));
    expect(onDelete).not.toHaveBeenCalled();
    fireEvent.click(screen.getByRole('button', { name: 'Yes, delete' }));

    expect(onDelete).toHaveBeenCalled();
  });

  it('blocks deletion and lists the classrooms that use the group', () => {
    renderForm({
      deletion: {
        kind: 'ready',
        canDelete: true,
        usages: [
          { classroomId: 'c1', classroomName: 'Aula 3', reasons: ['default', 'schedule'] },
          { classroomId: 'c2', classroomName: 'Informática 2', reasons: ['active'] },
        ],
      },
      onDelete: vi.fn(),
    });

    expect(screen.getByText(/these classrooms use it/)).toBeInTheDocument();
    expect(screen.getByText('Aula 3').closest('li')).toHaveTextContent(
      'Aula 3 — default group, schedule'
    );
    expect(screen.getByText('Informática 2').closest('li')).toHaveTextContent(
      'Informática 2 — active group'
    );
    expect(screen.queryByRole('button', { name: 'Delete group' })).not.toBeInTheDocument();
  });

  it('shows the delete error message', () => {
    renderForm({
      deletion: { kind: 'ready', canDelete: true, usages: [] },
      deleteError: 'forbidden',
      onDelete: vi.fn(),
    });

    expect(screen.getByText('Only the creator of the group can delete it.')).toBeInTheDocument();
  });
});
