import React, { createContext, useContext, useEffect, useMemo, useState } from 'react';

import { reportError } from './reportError';

export interface Branding {
  name: string;
  /** Root-relative path or absolute URL; `null` keeps the built-in icon. */
  logoUrl: string | null;
}

interface BrandingContextValue extends Branding {
  /** False until the server has answered, so a wrong brand never flashes on load. */
  ready: boolean;
}

interface PublicConfigResponse {
  branding?: { name?: unknown; logoUrl?: unknown };
}

export const DEFAULT_BRANDING: Branding = { name: 'OpenPath', logoUrl: null };

const CONFIG_TIMEOUT_MS = 5000;

const BrandingContext = createContext<BrandingContextValue>({ ...DEFAULT_BRANDING, ready: true });

function readText(value: unknown): string | null {
  return typeof value === 'string' && value.trim().length > 0 ? value.trim() : null;
}

async function fetchConfiguredBranding(): Promise<Partial<Branding>> {
  const response = await fetch('/api/config', { signal: AbortSignal.timeout(CONFIG_TIMEOUT_MS) });
  if (!response.ok) {
    throw new Error(`Public config request failed (${response.status.toString()})`);
  }
  const { branding } = (await response.json()) as PublicConfigResponse;
  const name = readText(branding?.name);
  const logoUrl = readText(branding?.logoUrl);
  return { ...(name ? { name } : {}), ...(logoUrl ? { logoUrl } : {}) };
}

interface BrandingProviderProps {
  children: React.ReactNode;
  /** Brand for the values the server does not configure. */
  fallback?: Branding;
}

export function BrandingProvider({ children, fallback = DEFAULT_BRANDING }: BrandingProviderProps) {
  const [configured, setConfigured] = useState<Partial<Branding> | null>(null);

  useEffect(() => {
    let active = true;
    fetchConfiguredBranding()
      .catch((error: unknown): Partial<Branding> => {
        reportError('Error fetching branding:', error);
        return {};
      })
      .then((branding) => {
        if (active) setConfigured(branding);
      })
      .catch(() => undefined);
    return () => {
      active = false;
    };
  }, []);

  const { name, logoUrl } = fallback;
  const value = useMemo<BrandingContextValue>(
    () => ({ name, logoUrl, ...configured, ready: configured !== null }),
    [name, logoUrl, configured]
  );

  return <BrandingContext.Provider value={value}>{children}</BrandingContext.Provider>;
}

export function useBranding(): BrandingContextValue {
  return useContext(BrandingContext);
}
