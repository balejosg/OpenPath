import { afterEach, describe, expect, it, vi } from 'vitest';
import { fireEvent, render, screen } from '@testing-library/react';

import { BrandingProvider } from '../../lib/branding';
import BrandLogo from '../BrandLogo';

const fallback = <span data-testid="fallback" />;

describe('BrandLogo', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('renders the fallback when no logo is configured', () => {
    render(<BrandLogo fallback={fallback} />);
    expect(screen.getByTestId('fallback')).toBeVisible();
    expect(screen.queryByTestId('brand-logo')).not.toBeInTheDocument();
  });

  it('renders the configured logo and returns to the fallback if it cannot load', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(() =>
        Promise.resolve({
          ok: true,
          json: () => Promise.resolve({ branding: { name: null, logoUrl: '/logo.svg' } }),
        })
      )
    );
    render(
      <BrandingProvider>
        <BrandLogo fallback={fallback} className="h-7" />
      </BrandingProvider>
    );

    const logo = await screen.findByTestId('brand-logo');
    expect(logo).toHaveAttribute('src', '/logo.svg');
    expect(logo).toHaveClass('h-7');

    fireEvent.error(logo);
    expect(screen.getByTestId('fallback')).toBeInTheDocument();
  });
});
