import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { ApproveRequestDialog } from '../ApproveRequestDialog';

const props = {
  title: 'Allow access',
  intro: 'Allow access to mail.site.example.',
  groupLine: 'Group: Grupo 1',
  scope: 'family' as const,
  unblock: false,
  duration: '1h' as const,
  isLoading: false,
  onScopeChange: vi.fn(),
  onUnblockChange: vi.fn(),
  onDurationChange: vi.fn(),
  onClose: vi.fn(),
  onConfirm: vi.fn(),
};

describe('ApproveRequestDialog', () => {
  it('asks to lift a block before it can be confirmed', () => {
    const onUnblockChange = vi.fn();
    render(
      <ApproveRequestDialog
        {...props}
        onUnblockChange={onUnblockChange}
        request={{
          domain: 'mail.site.example',
          blockCause: { kind: 'blocked_by_rule', matchedRule: 'site.example' },
        }}
      />
    );

    expect(screen.getByRole('button', { name: 'Confirm' })).toBeDisabled();
    fireEvent.click(screen.getByRole('checkbox'));
    expect(onUnblockChange).toHaveBeenCalledWith(true);
  });

  it('can be confirmed when nothing blocks the domain', () => {
    const onConfirm = vi.fn();
    render(
      <ApproveRequestDialog
        {...props}
        onConfirm={onConfirm}
        request={{ domain: 'mail.site.example' }}
      />
    );

    fireEvent.click(screen.getByRole('button', { name: 'Confirm' }));

    expect(onConfirm).toHaveBeenCalled();
    expect(screen.getByText('Group: Grupo 1')).toBeInTheDocument();
  });
});
