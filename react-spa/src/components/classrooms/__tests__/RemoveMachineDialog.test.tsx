import { fireEvent, render, screen } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import RemoveMachineDialog from '../RemoveMachineDialog';

const NOW = new Date('2026-12-05T12:00:00.000Z');

function setup(lastSeen: string | null) {
  const props = {
    machine: { id: 'machine-1', hostname: 'pc-01--0a1b2c3d4e5f', lastSeen },
    busy: false,
    onRequestDecommission: vi.fn(),
    onForgetMachine: vi.fn(),
    onClose: vi.fn(),
  };
  render(<RemoveMachineDialog {...props} />);
  return props;
}

describe('RemoveMachineDialog', () => {
  beforeEach(() => {
    vi.useFakeTimers({ toFake: ['Date'] });
    vi.setSystemTime(NOW);
  });
  afterEach(() => {
    vi.useRealTimers();
  });

  it('preselects uninstall when lastSeen is under 7 days and forget otherwise', () => {
    const { unmount } = render(
      <RemoveMachineDialog
        machine={{ id: 'm', hostname: 'pc', lastSeen: '2026-12-01T12:00:00.000Z' }}
        busy={false}
        onRequestDecommission={vi.fn()}
        onForgetMachine={vi.fn()}
        onClose={vi.fn()}
      />
    );
    expect(screen.getByRole('radio', { name: /uninstall and remove/i })).toBeChecked();
    unmount();

    render(
      <RemoveMachineDialog
        machine={{ id: 'm', hostname: 'pc', lastSeen: '2026-11-20T12:00:00.000Z' }}
        busy={false}
        onRequestDecommission={vi.fn()}
        onForgetMachine={vi.fn()}
        onClose={vi.fn()}
      />
    );
    expect(screen.getByRole('radio', { name: /remove without uninstalling/i })).toBeChecked();
  });

  it('preselects forget when the machine never connected', () => {
    setup(null);
    expect(screen.getByRole('radio', { name: /remove without uninstalling/i })).toBeChecked();
  });

  it('shows hostname and both option hints', () => {
    setup('2026-12-04T12:00:00.000Z');
    expect(screen.getByText('pc-01')).toBeInTheDocument();
    expect(
      screen.getByText(/uninstall OpenPath the next time it connects. It keeps filtering/)
    ).toBeInTheDocument();
  });

  it('confirm with uninstall calls onRequestDecommission(machine.id)', () => {
    const props = setup('2026-12-04T12:00:00.000Z');
    fireEvent.click(screen.getByRole('button', { name: 'Confirm' }));
    expect(props.onRequestDecommission).toHaveBeenCalledWith('machine-1');
    expect(props.onForgetMachine).not.toHaveBeenCalled();
    expect(props.onClose).toHaveBeenCalled();
  });

  it('confirm with forget calls onForgetMachine(machine.id)', () => {
    const props = setup('2026-12-04T12:00:00.000Z');
    fireEvent.click(screen.getByRole('radio', { name: /remove without uninstalling/i }));
    fireEvent.click(screen.getByRole('button', { name: 'Confirm' }));
    expect(props.onForgetMachine).toHaveBeenCalledWith('machine-1');
    expect(props.onRequestDecommission).not.toHaveBeenCalled();
  });

  it('makes each option label a touch target', () => {
    setup('2026-12-04T12:00:00.000Z');
    for (const radio of screen.getAllByRole('radio')) {
      expect(radio.closest('label')).toHaveClass('touch:min-h-11');
    }
  });

  it('forget option shows the unfiltered warning text', () => {
    setup('2026-12-04T12:00:00.000Z');
    expect(screen.getByText(/it will browse without a filter/)).toBeInTheDocument();
  });

  it('forceForget shows only forget, including when the prop changes while open', () => {
    const props = {
      machine: { id: 'm', hostname: 'pc', lastSeen: '2026-12-04T12:00:00.000Z' },
      busy: false,
      onRequestDecommission: vi.fn(),
      onForgetMachine: vi.fn(),
      onClose: vi.fn(),
    };
    const { rerender } = render(<RemoveMachineDialog {...props} />);
    rerender(<RemoveMachineDialog {...props} forceForget />);
    expect(screen.queryByRole('radio', { name: /uninstall and remove/i })).not.toBeInTheDocument();
    expect(screen.getByRole('radio', { name: /remove without uninstalling/i })).toBeChecked();
    expect(screen.getByText(/it will browse without a filter/)).toBeInTheDocument();
    fireEvent.click(screen.getByRole('button', { name: 'Confirm' }));
    expect(props.onForgetMachine).toHaveBeenCalledWith('m');
    expect(props.onRequestDecommission).not.toHaveBeenCalled();
  });
});
