import { render, screen, fireEvent } from '@testing-library/react';
import { describe, it, expect, vi } from 'vitest';
import { HierarchicalRuleRow } from '../HierarchicalRuleRow';
import { OpenPathI18nProvider } from '../../../i18n/product-i18n';

const baseRule = {
  id: 'r2',
  groupId: 'g',
  type: 'whitelist' as const,
  value: 'b.example.com',
  source: 'manual' as const,
  comment: null,
  createdAt: '2026-01-01T00:00:00Z',
};
const noop = () => undefined;
const baseProps = {
  isEditing: false,
  isSaving: false,
  isSelected: false,
  hasSelectionFeature: false,
  canEdit: true,
  readOnly: false,
  editValue: '',
  onStartEdit: noop,
  onSaveEdit: () => Promise.resolve(),
  onCancelEdit: noop,
  onDelete: noop,
  onSetEditValue: noop,
  onHandleEditKeyDown: noop,
};

describe('HierarchicalRuleRow enabled toggle', () => {
  it('calls onToggleEnabled with the rule when toggle button is clicked', () => {
    const onToggleEnabled = vi.fn();
    render(
      <table>
        <tbody>
          <HierarchicalRuleRow
            {...baseProps}
            rule={{ ...baseRule, enabled: true }}
            onToggleEnabled={onToggleEnabled}
          />
        </tbody>
      </table>
    );
    fireEvent.click(screen.getByTestId('toggle-enabled-button'));
    expect(onToggleEnabled).toHaveBeenCalledWith(expect.objectContaining({ id: 'r2' }));
  });

  it('dims the row when enabled=false', () => {
    const { container } = render(
      <table>
        <tbody>
          <HierarchicalRuleRow
            {...baseProps}
            rule={{ ...baseRule, enabled: false }}
            onToggleEnabled={noop}
          />
        </tbody>
      </table>
    );
    expect(container.querySelector('tr')?.className).toMatch(/opacity-60/);
  });
});

describe('HierarchicalRuleRow temporary approval badges', () => {
  it('shows the expiry time for an expiring rule', () => {
    const expiresAt = '2026-12-19T10:30:00Z';
    const expectedTime = new Date(expiresAt).toTimeString().slice(0, 5);
    render(
      <OpenPathI18nProvider locale="es">
        <table>
          <tbody>
            <HierarchicalRuleRow {...baseProps} rule={{ ...baseRule, expiresAt }} />
          </tbody>
        </table>
      </OpenPathI18nProvider>
    );
    expect(screen.getByText(`Hasta las ${expectedTime}`)).toBeInTheDocument();
  });

  it('shows "today only" for a rule that expires at local midnight', () => {
    const midnight = new Date();
    midnight.setHours(24, 0, 0, 0);
    render(
      <OpenPathI18nProvider locale="es">
        <table>
          <tbody>
            <HierarchicalRuleRow
              {...baseProps}
              rule={{ ...baseRule, expiresAt: midnight.toISOString() }}
            />
          </tbody>
        </table>
      </OpenPathI18nProvider>
    );
    expect(screen.getByText('Solo hoy')).toBeInTheDocument();
  });

  it('shows the class-ended label for class-bound rules', () => {
    render(
      <OpenPathI18nProvider locale="es">
        <table>
          <tbody>
            <HierarchicalRuleRow {...baseProps} rule={{ ...baseRule, untilClassEnds: true }} />
          </tbody>
        </table>
      </OpenPathI18nProvider>
    );
    expect(screen.getByText('Hasta fin de clase')).toBeInTheDocument();
  });

  it('localizes the rule type badge', () => {
    render(
      <OpenPathI18nProvider locale="es">
        <table>
          <tbody>
            <HierarchicalRuleRow
              {...baseProps}
              rule={{ ...baseRule, type: 'blocked_path' as const }}
            />
          </tbody>
        </table>
      </OpenPathI18nProvider>
    );

    expect(screen.getByText('Ruta bloqueada')).toBeInTheDocument();
    expect(screen.queryByText('Blocked path')).not.toBeInTheDocument();
  });
});

describe('HierarchicalRuleRow actions', () => {
  it('reveals them on hover, on keyboard focus and on touch devices', () => {
    render(
      <table>
        <tbody>
          <HierarchicalRuleRow {...baseProps} rule={baseRule} />
        </tbody>
      </table>
    );
    expect(screen.getByTestId('edit-button').parentElement).toHaveClass(
      'opacity-0',
      'group-hover:opacity-100',
      'group-has-focus-visible:opacity-100',
      'touch:opacity-100'
    );
  });
});
