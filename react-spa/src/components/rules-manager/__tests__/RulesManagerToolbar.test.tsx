import type { ComponentProps } from 'react';
import { fireEvent, render, screen } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { OpenPathI18nProvider } from '../../../i18n/product-i18n';
import { RulesManagerToolbar } from '../RulesManagerToolbar';

function renderToolbar(
  overrides: Partial<ComponentProps<typeof RulesManagerToolbar>> = {},
  locale?: 'en' | 'es'
) {
  const props: ComponentProps<typeof RulesManagerToolbar> = {
    readOnly: false,
    search: '',
    countsAll: 3,
    newValue: 'example.com',
    adding: false,
    loading: false,
    inputError: '',
    validationError: '',
    rulesCount: 3,
    detectedType: { type: 'whitelist', confidence: 'high' },
    onSearchChange: vi.fn(),
    onInputChange: vi.fn(),
    onAddRule: vi.fn(),
    onAddKeyDown: vi.fn(),
    onOpenImport: vi.fn(),
    onExport: vi.fn(),
    ...overrides,
  };

  const toolbar = <RulesManagerToolbar {...props} />;
  return render(
    locale ? <OpenPathI18nProvider locale={locale}>{toolbar}</OpenPathI18nProvider> : toolbar
  );
}

describe('RulesManagerToolbar', () => {
  it('forwards search and add-rule actions and renders type guidance', () => {
    const onSearchChange = vi.fn();
    const onInputChange = vi.fn();
    const onAddRule = vi.fn();
    const onOpenImport = vi.fn();
    const onExport = vi.fn();

    render(
      <RulesManagerToolbar
        readOnly={false}
        search=""
        countsAll={3}
        newValue="example.com"
        adding={false}
        loading={false}
        inputError=""
        validationError=""
        rulesCount={3}
        detectedType={{ type: 'whitelist', confidence: 'high' }}
        onSearchChange={onSearchChange}
        onInputChange={onInputChange}
        onAddRule={onAddRule}
        onAddKeyDown={vi.fn()}
        onOpenImport={onOpenImport}
        onExport={onExport}
      />
    );

    fireEvent.change(screen.getByPlaceholderText('Search across 3 rules...'), {
      target: { value: 'google' },
    });
    fireEvent.change(screen.getByPlaceholderText('Add domain or URL to allow...'), {
      target: { value: 'docs.example.com' },
    });
    fireEvent.click(screen.getByRole('button', { name: /add/i }));
    fireEvent.click(screen.getByRole('button', { name: /import/i }));

    expect(onSearchChange).toHaveBeenCalledWith('google');
    expect(onInputChange).toHaveBeenCalledWith('docs.example.com');
    expect(onAddRule).toHaveBeenCalled();
    expect(onOpenImport).toHaveBeenCalled();
    expect(screen.getByText(/Will be added as/i)).toBeInTheDocument();
  });

  it('switches intent and offers whole-domain allow or block-instead shortcuts', () => {
    const onRuleIntentChange = vi.fn();
    const onAddWholeDomain = vi.fn();

    const { rerender } = renderToolbar({
      ruleIntent: 'allow',
      newValue: 'https://es.wikipedia.org/wiki/Fotosintesis',
      detectedType: {
        type: 'allowed_path',
        confidence: 'high',
        extractedHost: 'es.wikipedia.org',
      },
      onRuleIntentChange,
      onAddWholeDomain,
    });

    fireEvent.click(screen.getByRole('button', { name: 'Allow all of es.wikipedia.org' }));
    expect(onAddWholeDomain).toHaveBeenCalledTimes(1);

    fireEvent.click(screen.getByRole('button', { name: 'Block' }));
    expect(onRuleIntentChange).toHaveBeenCalledWith('block');

    rerender(
      <RulesManagerToolbar
        readOnly={false}
        search=""
        countsAll={3}
        ruleIntent="allow"
        newValue="classroom.google.com"
        adding={false}
        loading={false}
        inputError=""
        validationError=""
        rulesCount={3}
        detectedType={{
          type: 'whitelist',
          confidence: 'high',
          cleanedValue: 'classroom.google.com',
          alreadyCoveredByRoot: 'google.com',
          suggestedIntent: 'block',
        }}
        onSearchChange={vi.fn()}
        onRuleIntentChange={onRuleIntentChange}
        onInputChange={vi.fn()}
        onAddRule={vi.fn()}
        onAddKeyDown={vi.fn()}
        onOpenImport={vi.fn()}
        onExport={vi.fn()}
      />
    );

    expect(
      screen.getByText('"classroom.google.com" is already allowed by "google.com".')
    ).toBeInTheDocument();
    expect(screen.getByRole('button', { name: /add/i })).toBeDisabled();
    fireEvent.click(screen.getByRole('button', { name: 'Block it instead?' }));
    expect(onRuleIntentChange).toHaveBeenCalledWith('block');
  });

  it('localizes the detected rule type guidance in Spanish', () => {
    renderToolbar(
      {
        newValue: 'ads.google.com',
        detectedType: { type: 'blocked_subdomain', confidence: 'medium' },
      },
      'es'
    );

    expect(screen.getByText(/Se añadirá como:/)).toBeInTheDocument();
    expect(screen.getByText('Subdominio bloqueado')).toBeInTheDocument();
    expect(screen.getByText(/\(sugerido\)/)).toBeInTheDocument();
    expect(screen.queryByText('Blocked subdomain')).not.toBeInTheDocument();
  });
});
