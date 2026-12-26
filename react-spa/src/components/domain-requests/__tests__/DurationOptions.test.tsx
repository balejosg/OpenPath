import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { DurationOptions } from '../DurationOptions';

describe('DurationOptions', () => {
  it('offers the class duration only when a class is running', () => {
    const onChange = vi.fn();
    const { rerender } = render(
      <DurationOptions value="1h" classDurationAvailable={false} onChange={onChange} />
    );

    expect(screen.getAllByRole('radio')).toHaveLength(4);
    fireEvent.click(screen.getByRole('radio', { name: /permanent/i }));
    expect(onChange).toHaveBeenCalledWith('permanent');

    rerender(<DurationOptions value="class" classDurationAvailable onChange={onChange} />);
    expect(screen.getAllByRole('radio')).toHaveLength(5);
  });

  it('leaves only permanent enabled when asked to', () => {
    render(
      <DurationOptions
        value="permanent"
        classDurationAvailable={false}
        permanentOnly
        onChange={vi.fn()}
      />
    );

    const enabled = screen.getAllByRole('radio').filter((radio) => !radio.hasAttribute('disabled'));
    expect(enabled).toHaveLength(1);
    expect(enabled[0]).toBeChecked();
  });
});
