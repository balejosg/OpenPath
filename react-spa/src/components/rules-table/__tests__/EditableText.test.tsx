import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { EditableText } from '../EditableText';

describe('EditableText', () => {
  it('is a button that starts editing, with a touch target of 24px or more', () => {
    const onStartEdit = vi.fn();
    render(
      <EditableText title="Click to edit" className="font-mono" onStartEdit={onStartEdit}>
        example.org
      </EditableText>
    );

    const button = screen.getByRole('button', { name: 'example.org' });
    fireEvent.click(screen.getByText('example.org'));

    expect(onStartEdit).toHaveBeenCalledTimes(1);
    expect(button).toHaveAttribute('type', 'button');
    expect(button).toHaveAttribute('title', 'Click to edit');
    expect(button).toHaveClass('touch:min-h-6', 'touch:min-w-6');
    expect(screen.getByText('example.org')).toHaveClass('font-mono');
  });

  it('keeps its click away from the row around it', () => {
    const onRowClick = vi.fn();
    render(
      <div onClick={onRowClick}>
        <EditableText onStartEdit={vi.fn()}>example.org</EditableText>
      </div>
    );

    fireEvent.click(screen.getByRole('button'));

    expect(onRowClick).not.toHaveBeenCalled();
  });

  it('takes a name of its own when the text says nothing', () => {
    render(
      <EditableText ariaLabel="Edit comment" onStartEdit={vi.fn()}>
        -
      </EditableText>
    );

    expect(screen.getByRole('button', { name: 'Edit comment' })).toBeInTheDocument();
  });

  it('is plain text when it cannot be edited', () => {
    render(<EditableText title="Full comment">example.org</EditableText>);

    expect(screen.queryByRole('button')).not.toBeInTheDocument();
    expect(screen.getByText('example.org')).toHaveAttribute('title', 'Full comment');
  });
});
