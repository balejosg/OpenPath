import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';

import { MachineRowMenu } from '../MachineRowMenu';

function renderMenu(onSelect = vi.fn()) {
  render(
    <div>
      <p>outside</p>
      <MachineRowMenu label="More actions for pc-01" items={[{ label: 'Forget', onSelect }]} />
    </div>
  );
  return { onSelect, trigger: screen.getByRole('button', { name: 'More actions for pc-01' }) };
}

describe('MachineRowMenu', () => {
  it('opens, runs the chosen item and closes', () => {
    const { onSelect, trigger } = renderMenu();
    expect(trigger).toHaveAttribute('aria-haspopup', 'menu');
    expect(trigger).toHaveAttribute('aria-expanded', 'false');

    fireEvent.click(trigger);
    expect(trigger).toHaveAttribute('aria-expanded', 'true');
    fireEvent.click(screen.getByRole('menuitem', { name: 'Forget' }));

    expect(onSelect).toHaveBeenCalledTimes(1);
    expect(screen.queryByRole('menu')).not.toBeInTheDocument();
  });

  it('closes on Escape and on a click outside', () => {
    const { onSelect, trigger } = renderMenu();

    fireEvent.click(trigger);
    fireEvent.keyDown(document, { key: 'Escape' });
    expect(screen.queryByRole('menu')).not.toBeInTheDocument();

    fireEvent.click(trigger);
    fireEvent.mouseDown(screen.getByText('outside'));
    expect(screen.queryByRole('menu')).not.toBeInTheDocument();
    expect(onSelect).not.toHaveBeenCalled();
  });
});
