import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  applyBranding,
  fetchBranding,
  type Branding,
  type BrandingStorage,
} from '../src/lib/branding.js';

const BUNDLED_LOGO = 'moz-extension://id/icons/icon-96.png';
const CONFIGURED = { branding: { name: 'Example School', logoUrl: '/brand/logo.svg' } };

function respond(body: unknown, status = 200): typeof fetch {
  return () => Promise.resolve(new Response(JSON.stringify(body), { status }));
}

function createView(): {
  classes: Set<string>;
  view: Parameters<typeof applyBranding>[0];
} {
  const classes = new Set<string>();
  const classList = {
    add: (name: string) => classes.add(name),
    remove: (name: string) => classes.delete(name),
  } as unknown as DOMTokenList;
  return {
    classes,
    view: {
      row: { classList },
      name: { textContent: 'OpenPath' },
      logo: { src: BUNDLED_LOGO, onerror: null },
    },
  };
}

function createStorage(cached?: Branding): { items: Record<string, unknown> } & BrandingStorage {
  const items: Record<string, unknown> = cached ? { branding: cached } : {};
  return {
    items,
    get: (): Promise<Record<string, unknown>> => Promise.resolve(items),
    set: (next): Promise<void> => {
      Object.assign(items, next);
      return Promise.resolve();
    },
  };
}

const loadEndpoints = (): Promise<string[]> => Promise.resolve(['https://api.example.test']);

void describe('branding', () => {
  void test('resolves a root-relative logo against the server', async () => {
    assert.deepEqual(await fetchBranding(['https://api.example.test'], respond(CONFIGURED)), {
      name: 'Example School',
      logoUrl: 'https://api.example.test/brand/logo.svg',
    });
  });

  void test('ignores missing branding and logos that are not http(s)', async () => {
    const endpoints = ['https://api.example.test'];
    assert.deepEqual(await fetchBranding(endpoints, respond({ googleClientId: '' })), {
      name: null,
      logoUrl: null,
    });
    const unsafe = { branding: { name: 'X', logoUrl: 'javascript:alert(1)' } };
    assert.equal((await fetchBranding(endpoints, respond(unsafe))).logoUrl, null);
  });

  void test('hides the row on the first visit until the server brand is known', async () => {
    const { classes, view } = createView();
    const storage = createStorage();

    const applied = applyBranding(view, {
      storage,
      loadEndpoints,
      fetchImpl: respond(CONFIGURED),
    });
    assert.ok(classes.has('pending'));
    await applied;

    assert.ok(!classes.has('pending'));
    assert.equal(view.name.textContent, 'Example School');
    assert.equal(view.logo.src, 'https://api.example.test/brand/logo.svg');
    assert.deepEqual(storage.items.branding, {
      name: 'Example School',
      logoUrl: 'https://api.example.test/brand/logo.svg',
    });
  });

  void test('keeps the cached brand when the server cannot be reached', async () => {
    const { classes, view } = createView();
    await applyBranding(view, {
      storage: createStorage({ name: 'Cached School', logoUrl: null }),
      loadEndpoints,
      fetchImpl: () => Promise.reject(new Error('offline')),
    });

    assert.equal(view.name.textContent, 'Cached School');
    assert.equal(view.logo.src, BUNDLED_LOGO);
    assert.ok(!classes.has('pending'));
  });

  void test('returns to the bundled brand when the server stops configuring one', async () => {
    const { view } = createView();
    await applyBranding(view, {
      storage: createStorage({ name: 'Old School', logoUrl: 'https://api.example.test/old.svg' }),
      loadEndpoints,
      fetchImpl: respond({ branding: { name: null, logoUrl: null } }),
    });

    assert.equal(view.name.textContent, 'OpenPath');
    assert.equal(view.logo.src, BUNDLED_LOGO);
  });

  void test('shows the bundled brand when there is no server or cache', async () => {
    const { classes, view } = createView();
    await applyBranding(view, {
      storage: createStorage(),
      loadEndpoints: () => Promise.resolve([]),
    });

    assert.equal(view.name.textContent, 'OpenPath');
    assert.ok(!classes.has('pending'));
  });

  void test('falls back to the bundled icon when the logo cannot load', async () => {
    const { view } = createView();
    await applyBranding(view, {
      storage: createStorage(),
      loadEndpoints,
      fetchImpl: respond(CONFIGURED),
    });

    (view.logo.onerror as () => void)();
    assert.equal(view.logo.src, BUNDLED_LOGO);
  });
});
