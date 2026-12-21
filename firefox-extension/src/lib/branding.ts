import { getErrorMessage, logger } from './logger.js';
import { fetchWithFallback } from './request-api.js';

/** `null` values keep the bundled name and icon. */
export interface Branding {
  name: string | null;
  logoUrl: string | null;
}

export interface BrandingStorage {
  get: (key: string) => Promise<Record<string, unknown>>;
  set: (items: Record<string, unknown>) => Promise<void>;
}

export interface BrandingView {
  row: Pick<HTMLElement, 'classList'>;
  name: Pick<HTMLElement, 'textContent'>;
  logo: Pick<HTMLImageElement, 'src' | 'onerror'>;
}

const STORAGE_KEY = 'branding';
const FETCH_TIMEOUT_MS = 3000;

function readText(value: unknown): string | null {
  return typeof value === 'string' && value.trim().length > 0 ? value.trim() : null;
}

function resolveLogoUrl(value: unknown, baseUrl: string): string | null {
  const text = readText(value);
  if (!text) return null;
  try {
    const url = new URL(text, baseUrl);
    return url.protocol === 'https:' || url.protocol === 'http:' ? url.href : null;
  } catch {
    return null;
  }
}

/** Reads the brand from the public configuration of the server this computer belongs to. */
export async function fetchBranding(
  endpoints: string[],
  fetchImpl: typeof fetch = fetch
): Promise<Branding> {
  const response = await fetchWithFallback(
    endpoints,
    '/api/config',
    { method: 'GET', credentials: 'omit' },
    FETCH_TIMEOUT_MS,
    fetchImpl
  );
  if (!response.ok) {
    throw new Error(`Public config request failed (${response.status.toString()})`);
  }
  const { branding } = (await response.json()) as {
    branding?: { name?: unknown; logoUrl?: unknown };
  };
  return {
    name: readText(branding?.name),
    logoUrl: resolveLogoUrl(branding?.logoUrl, response.url || (endpoints[0] ?? '')),
  };
}

async function readCachedBranding(storage: BrandingStorage): Promise<Branding | null> {
  const cached = (await storage.get(STORAGE_KEY))[STORAGE_KEY] as Partial<Branding> | undefined;
  if (!cached) return null;
  return { name: readText(cached.name), logoUrl: readText(cached.logoUrl) };
}

/**
 * Shows the cached brand at once and refreshes it from the server. The first time
 * there is no cache, so the row stays hidden until the server answers or fails:
 * students never see one brand replaced by another.
 */
export async function applyBranding(
  view: BrandingView,
  deps: {
    storage: BrandingStorage;
    loadEndpoints: () => Promise<string[]>;
    fetchImpl?: typeof fetch;
  }
): Promise<void> {
  const bundledName = view.name.textContent;
  const bundledLogo = view.logo.src;
  const show = (branding: Branding): void => {
    view.name.textContent = branding.name ?? bundledName;
    view.logo.onerror = (): void => {
      view.logo.onerror = null;
      view.logo.src = bundledLogo;
    };
    const logo = branding.logoUrl ?? bundledLogo;
    if (view.logo.src !== logo) {
      view.logo.src = logo;
    }
  };

  view.row.classList.add('pending');
  try {
    const cached = await readCachedBranding(deps.storage).catch(() => null);
    if (cached) {
      show(cached);
      view.row.classList.remove('pending');
    }

    const endpoints = await deps.loadEndpoints();
    if (endpoints.length === 0) return;
    const branding = await fetchBranding(endpoints, deps.fetchImpl);
    show(branding);
    await deps.storage.set({ [STORAGE_KEY]: branding });
  } catch (error) {
    logger.warn('[Branding] Failed to refresh the brand', { error: getErrorMessage(error) });
  } finally {
    view.row.classList.remove('pending');
  }
}
