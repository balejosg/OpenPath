import { afterEach, describe, expect, it, vi } from 'vitest';
import { render, screen, waitFor } from '@testing-library/react';

import { BrandingProvider, useBranding } from '../branding';

function Probe() {
  const { name, logoUrl, ready } = useBranding();
  return <p data-testid="probe">{`${name}|${logoUrl ?? 'none'}|${ready ? 'ready' : 'pending'}`}</p>;
}

function stubConfig(body: unknown, ok = true): void {
  vi.stubGlobal(
    'fetch',
    vi.fn(() => Promise.resolve({ ok, status: ok ? 200 : 502, json: () => Promise.resolve(body) }))
  );
}

describe('BrandingProvider', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('uses the product brand without a provider', () => {
    render(<Probe />);
    expect(screen.getByTestId('probe')).toHaveTextContent('OpenPath|none|ready');
  });

  it('stays pending until the server answers, then shows the configured brand', async () => {
    stubConfig({ branding: { name: 'Example School', logoUrl: '/brand/logo.svg' } });
    render(
      <BrandingProvider>
        <Probe />
      </BrandingProvider>
    );

    expect(screen.getByTestId('probe')).toHaveTextContent('pending');
    await waitFor(() => {
      expect(screen.getByTestId('probe')).toHaveTextContent('Example School|/brand/logo.svg|ready');
    });
    expect(fetch).toHaveBeenCalledWith('/api/config', expect.anything());
  });

  it.each([
    ['nothing is configured', { branding: { name: null, logoUrl: null } }, true],
    ['the server predates branding', { googleClientId: '' }, true],
    ['the server answers with an error', {}, false],
  ])('falls back to the wrapper brand when %s', async (_case, body, ok) => {
    vi.spyOn(console, 'error').mockImplementation(() => undefined);
    stubConfig(body, ok);
    render(
      <BrandingProvider fallback={{ name: 'Wrapper', logoUrl: '/wrapper.svg' }}>
        <Probe />
      </BrandingProvider>
    );

    await waitFor(() => {
      expect(screen.getByTestId('probe')).toHaveTextContent('Wrapper|/wrapper.svg|ready');
    });
  });
});
