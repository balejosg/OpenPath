import assert from 'node:assert';
import { afterEach, describe, test } from 'node:test';

import { main } from '../src/blocked-page.js';
import { installFakeClock, type FakeClock } from './fake-clock.js';

class MockElement {
  private currentTextContent = '';
  value = '';
  disabled = false;
  hidden = false;
  readonly style: { display: string } = { display: '' };
  readonly classes = new Set<string>();
  readonly scrollIntoViewCalls: (ScrollIntoViewOptions | undefined)[] = [];
  private readonly listeners = new Map<string, (() => void)[]>();

  constructor(
    private readonly onTextContentSet: ((value: string) => void) | null = null,
    private readonly onListenerAdded: ((event: string) => void) | null = null
  ) {}

  scrollIntoView(options?: ScrollIntoViewOptions): void {
    this.scrollIntoViewCalls.push(options);
  }

  get textContent(): string {
    return this.currentTextContent;
  }

  set textContent(value: string) {
    this.currentTextContent = value;
    this.onTextContentSet?.(value);
  }

  readonly classList = {
    add: (className: string): void => {
      this.classes.add(className);
    },
    remove: (...classNames: string[]): void => {
      for (const className of classNames) {
        this.classes.delete(className);
      }
    },
  };

  addEventListener(event: string, listener: () => void): void {
    const listeners = this.listeners.get(event) ?? [];
    listeners.push(listener);
    this.listeners.set(event, listeners);
    this.onListenerAdded?.(event);
  }

  click(): void {
    for (const listener of this.listeners.get('click') ?? []) {
      listener();
    }
  }
}

function waitForAsyncHandlers(): Promise<void> {
  return new Promise((resolve) => {
    setTimeout(resolve, 0);
  });
}

async function waitUntil(predicate: () => boolean, timeoutMs = 200): Promise<void> {
  const expiresAt = Date.now() + timeoutMs;
  do {
    if (predicate()) {
      return;
    }
    await waitForAsyncHandlers();
  } while (Date.now() < expiresAt);

  throw new Error('Timed out waiting for blocked page async handlers');
}

function clearBlockedPageGlobals(): void {
  const globalRecord = globalThis as {
    document?: unknown;
    navigator?: unknown;
    window?: unknown;
  };

  delete globalRecord.document;
  delete globalRecord.navigator;
  delete globalRecord.window;
}

void describe('blocked page entrypoint', () => {
  void test('renders display context from the blocked page query string', () => {
    clearBlockedPageGlobals();

    const elements = new Map(
      [
        'blocked-domain',
        'blocked-error',
        'blocked-origin',
        'go-back',
        'copy-domain',
        'request-reason',
        'submit-unblock-request',
      ].map((id) => [id, new MockElement()])
    );

    Object.defineProperties(globalThis, {
      document: {
        configurable: true,
        value: {
          getElementById: (id: string): MockElement | null => elements.get(id) ?? null,
        },
      },
      navigator: {
        configurable: true,
        value: {
          clipboard: {
            writeText: (): Promise<void> => Promise.resolve(),
          },
        },
      },
      window: {
        configurable: true,
        value: {
          history: { length: 1, back: (): void => undefined },
          location: {
            replace: (): void => undefined,
            search:
              '?blockedUrl=https%3A%2F%2Flearning.example%2Flesson&error=NS_ERROR_UNKNOWN_HOST',
          },
        },
      },
    });

    main();

    assert.equal(elements.get('blocked-domain')?.textContent, 'learning.example');
    assert.equal(elements.get('blocked-error')?.textContent, 'NS_ERROR_UNKNOWN_HOST');
    assert.equal(elements.get('blocked-origin')?.textContent, 'unknown');
  });

  void test('publishes the blocked domain only after the submit handler is registered', () => {
    clearBlockedPageGlobals();
    const events: string[] = [];
    const elements = new Map<string, MockElement>([
      ['blocked-domain', new MockElement((value) => events.push(`domain:${value}`))],
      ['blocked-error', new MockElement()],
      ['blocked-origin', new MockElement()],
      ['go-back', new MockElement()],
      ['copy-domain', new MockElement()],
      ['request-reason', new MockElement()],
      [
        'submit-unblock-request',
        new MockElement(null, (event) => events.push(`submit-listener:${event}`)),
      ],
    ]);

    Object.defineProperties(globalThis, {
      document: {
        configurable: true,
        value: { getElementById: (id: string): MockElement | null => elements.get(id) ?? null },
      },
      navigator: {
        configurable: true,
        value: { clipboard: { writeText: (): Promise<void> => Promise.resolve() } },
      },
      window: {
        configurable: true,
        value: {
          history: { length: 1, back: (): void => undefined },
          location: {
            replace: (): void => undefined,
            search: '?blockedUrl=https%3A%2F%2Fready.example%2Flesson',
          },
        },
      },
    });

    main();

    assert.ok(events.indexOf('submit-listener:click') < events.indexOf('domain:ready.example'));
  });

  void test('submits unblock requests directly through native messaging when available', async () => {
    clearBlockedPageGlobals();

    const elements = new Map(
      [
        'blocked-domain',
        'blocked-error',
        'blocked-origin',
        'copy-feedback',
        'go-back',
        'copy-domain',
        'request-reason',
        'request-status',
        'submit-unblock-request',
      ].map((id) => [id, new MockElement()])
    );
    const reasonInput = elements.get('request-reason');
    if (!reasonInput) {
      throw new Error('request-reason fixture missing');
    }
    reasonInput.value = 'needed for class';

    const nativeMessages: unknown[] = [];
    const runtimeMessages: unknown[] = [];
    const fetchBodies: unknown[] = [];
    const navigations: string[] = [];
    const originalFetch = globalThis.fetch;

    Object.defineProperties(globalThis, {
      browser: {
        configurable: true,
        value: {
          permissions: {
            contains: () => Promise.resolve(true),
          },
          runtime: {
            getManifest: () => ({ version: '2.0.0-test' }),
            sendMessage: (message: unknown) => {
              runtimeMessages.push(message);
              const action = (message as { action?: string }).action;
              if (action === 'getBlockedPageContext') {
                return Promise.resolve({
                  success: true,
                  context: {
                    originalUrl: 'https://blocked.example/lesson?x=1',
                  },
                });
              }
              if (action === 'getLocalPolicyVersion') {
                return Promise.resolve({ success: true, version: 'v1' });
              }
              if (action === 'verifyDomains') {
                return Promise.resolve({
                  success: true,
                  results: [{ domain: 'blocked.example', inWhitelist: true }],
                });
              }
              return Promise.resolve({ success: true });
            },
            sendNativeMessage: (_hostName: string, message: unknown) => {
              nativeMessages.push(message);
              const action = (message as { action?: string }).action;
              if (action === 'get-config') {
                return Promise.resolve({
                  success: true,
                  requestApiUrl: 'https://api.example',
                  fallbackApiUrls: [],
                  enableRequests: true,
                });
              }
              if (action === 'get-hostname') {
                return Promise.resolve({ success: true, hostname: 'lab-pc-01' });
              }
              if (action === 'get-machine-token') {
                return Promise.resolve({ success: true, token: 'machine-token' });
              }
              return Promise.resolve({ success: true });
            },
          },
        },
      },
      document: {
        configurable: true,
        value: {
          getElementById: (id: string): MockElement | null => elements.get(id) ?? null,
        },
      },
      fetch: {
        configurable: true,
        value: (url: string, init?: RequestInit) => {
          if (url.endsWith('/api/requests/status/request-1')) {
            return Promise.resolve(
              new Response(
                JSON.stringify({ success: true, status: 'approved', domain: 'blocked.example' }),
                {
                  status: 200,
                  headers: { 'Content-Type': 'application/json' },
                }
              )
            );
          }

          fetchBodies.push(typeof init?.body === 'string' ? JSON.parse(init.body) : {});
          return Promise.resolve(
            new Response(JSON.stringify({ success: true, id: 'request-1', status: 'pending' }), {
              status: 200,
              headers: { 'Content-Type': 'application/json' },
            })
          );
        },
      },
      navigator: {
        configurable: true,
        value: {
          clipboard: {
            writeText: (): Promise<void> => Promise.resolve(),
          },
        },
      },
      window: {
        configurable: true,
        value: {
          history: { length: 1, back: (): void => undefined },
          location: {
            replace: (url: string): void => {
              navigations.push(url);
            },
            search:
              '?domain=blocked.example&origin=https%3A%2F%2Flesson.example%2F&error=WINDOWS_CANARY',
          },
          sessionStorage: {
            getItem: () => null,
            removeItem: () => undefined,
            setItem: () => undefined,
          },
          setTimeout,
        },
      },
    });

    try {
      main();
      elements.get('submit-unblock-request')?.click();
      await waitUntil(() => navigations.length > 0);

      assert.deepEqual(
        runtimeMessages.map((message) => (message as { action?: string }).action),
        [
          'getBlockedPageContext',
          'getLocalPolicyVersion',
          'verifyDomains',
          'triggerWhitelistUpdate',
          'verifyDomains',
        ]
      );
      assert.deepEqual(
        runtimeMessages.find(
          (message) => (message as { action?: string }).action === 'triggerWhitelistUpdate'
        ),
        { action: 'triggerWhitelistUpdate', domains: ['blocked.example'] }
      );
      assert.ok(
        nativeMessages.some((message) => (message as { action?: string }).action === 'get-config')
      );
      assert.deepEqual(fetchBodies, [
        {
          client_version: '2.0.0-test',
          domain: 'blocked.example',
          error_type: 'WINDOWS_CANARY',
          hostname: 'lab-pc-01',
          origin_host: 'https://lesson.example/',
          reason: 'needed for class',
          token: 'machine-token',
        },
      ]);
      assert.match(elements.get('request-status')?.textContent ?? '', /Request approved/);
      assert.deepEqual(navigations, ['https://blocked.example/lesson?x=1']);
    } finally {
      Object.defineProperty(globalThis, 'fetch', {
        configurable: true,
        value: originalFetch,
      });
    }
  });

  void test('scrolls the request outcome into view when the student submits', async () => {
    clearBlockedPageGlobals();

    const { elements } = installSubmitFixture({
      submitPayload: { success: true, status: 'pending' },
    });
    const status = elements.get('request-status');
    assert.ok(status);

    main();
    status.scrollIntoViewCalls.length = 0;
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => status.textContent.includes('remains pending'));

    assert.ok(status.scrollIntoViewCalls.length > 0);
    assert.deepEqual(status.scrollIntoViewCalls.at(-1), { block: 'nearest' });
  });

  void test('shows the loopback message and submits localhost while restoring the original host URL', async () => {
    clearBlockedPageGlobals();

    const { elements, message, navigations, runtimeMessages } = installSubmitFixture({
      blockedDomain: '127.0.0.1',
      error: 'LOOPBACK_NOT_ALLOWED:127.0.0.1',
      originalUrl: 'http://127.0.0.1:8080/juego.html',
      statusPayloads: [{ success: true, status: 'approved', domain: 'localhost' }],
      verifyResponse: {
        success: true,
        results: [{ domain: 'localhost', inWhitelist: true }],
      },
    });

    main();
    assert.match(
      message.textContent,
      /Pages from this computer \(localhost\) are not allowed in this class/
    );
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => navigations.length > 0);

    assert.deepEqual(
      runtimeMessages.find(
        (entry) => (entry as { action?: string }).action === 'submitBlockedDomainRequest'
      ),
      {
        action: 'submitBlockedDomainRequest',
        domain: 'localhost',
        reason: 'needed for class',
        error: 'LOOPBACK_NOT_ALLOWED:127.0.0.1',
      }
    );
    assert.deepEqual(
      runtimeMessages.find(
        (entry) => (entry as { action?: string }).action === 'getBlockedPageContext'
      ),
      { action: 'getBlockedPageContext', domain: '127.0.0.1' }
    );
    assert.deepEqual(navigations, ['http://127.0.0.1:8080/juego.html']);
  });

  void test('submits canonical localhost through the direct native runtime branch', async () => {
    clearBlockedPageGlobals();

    const { elements, fetchBodies, navigations, runtimeMessages } = installSubmitFixture({
      blockedDomain: '127.0.0.1',
      error: 'LOOPBACK_NOT_ALLOWED:127.0.0.1',
      nativeSubmit: true,
      originalUrl: 'http://127.0.0.1:8080/juego.html',
      statusPayloads: [{ success: true, status: 'approved', domain: 'localhost' }],
      verifyResponse: {
        success: true,
        results: [{ domain: 'localhost', inWhitelist: true }],
      },
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => navigations.length > 0);

    assert.equal((fetchBodies[0] as { domain?: string } | undefined)?.domain, 'localhost');
    assert.deepEqual(
      runtimeMessages.find(
        (entry) => (entry as { action?: string }).action === 'getBlockedPageContext'
      ),
      { action: 'getBlockedPageContext', domain: '127.0.0.1' }
    );
    assert.deepEqual(navigations, ['http://127.0.0.1:8080/juego.html']);
  });

  void test('shows the Spanish loopback message in the message paragraph', () => {
    clearBlockedPageGlobals();
    const messageElement = new MockElement();

    Object.defineProperties(globalThis, {
      browser: {
        configurable: true,
        value: {
          i18n: {
            getMessage: (key: string): string =>
              key === 'blockedLoopbackMessage' ? 'localhost no está permitido en este grupo' : '',
          },
        },
      },
      document: {
        configurable: true,
        value: {
          getElementById: (): null => null,
          getElementsByClassName: (
            className: string
          ): { item: (index: number) => MockElement | null } => ({
            item: (index: number): MockElement | null =>
              className === 'message' && index === 0 ? messageElement : null,
          }),
        },
      },
      window: {
        configurable: true,
        value: {
          history: { length: 1, back: (): void => undefined },
          location: {
            replace: (): void => undefined,
            search: '?domain=localhost&error=LOOPBACK_NOT_ALLOWED%3Alocalhost',
          },
        },
      },
    });

    main();

    assert.equal(messageElement.textContent, 'localhost no está permitido en este grupo');
  });

  void test('shows the localized local-content message and keeps the request form', () => {
    for (const [locale, expected] of [
      ['en', 'Files from this computer cannot be opened in this class'],
      ['es', 'No se pueden abrir archivos de este equipo en esta clase'],
    ] as const) {
      clearBlockedPageGlobals();
      const messageElement = new MockElement();
      const elements = new Map(
        [
          'blocked-domain',
          'blocked-error',
          'blocked-origin',
          'go-back',
          'copy-domain',
          'request-form',
        ].map((id) => [id, new MockElement()])
      );

      Object.defineProperties(globalThis, {
        browser: {
          configurable: true,
          value: {
            i18n: {
              getMessage: (key: string): string =>
                key === 'blockedLocalContentMessage' ? expected : '',
            },
          },
        },
        document: {
          configurable: true,
          value: {
            getElementById: (id: string): MockElement | null => elements.get(id) ?? null,
            getElementsByClassName: (
              className: string
            ): { item: (index: number) => MockElement | null } => ({
              item: (index: number): MockElement | null =>
                className === 'message' && index === 0 ? messageElement : null,
            }),
          },
        },
        navigator: {
          configurable: true,
          value: { clipboard: { writeText: (): Promise<void> => Promise.resolve() } },
        },
        window: {
          configurable: true,
          value: {
            history: { length: 1, back: (): void => undefined },
            location: {
              replace: (): void => undefined,
              search: '?domain=juego.html&error=LOCAL_CONTENT_NOT_ALLOWED',
            },
          },
        },
      });

      main();

      assert.equal(messageElement.textContent, expected, locale);
      assert.equal(elements.get('blocked-domain')?.textContent, 'juego.html', locale);
      assert.equal(elements.get('request-form')?.hidden, false, locale);
      assert.equal(elements.get('request-form')?.style.display, '', locale);
    }
  });

  void test('requests the file:// rule for a local file without sending its name', async () => {
    clearBlockedPageGlobals();

    const { elements, navigations, runtimeMessages } = installSubmitFixture({
      blockedDomain: 'juego de Ana.html',
      error: 'LOCAL_CONTENT_NOT_ALLOWED',
      statusPayloads: [{ success: true, status: 'approved', domain: 'file://' }],
      localContentResponses: [
        { success: true, allowed: false },
        { success: true, allowed: true },
      ],
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() =>
      (elements.get('request-status')?.textContent ?? '').includes('Open the file again')
    );

    assert.deepEqual(runtimeMessages, [
      {
        action: 'submitBlockedDomainRequest',
        domain: 'file://',
        reason: 'needed for class',
        error: 'LOCAL_CONTENT_NOT_ALLOWED',
      },
      { action: 'triggerWhitelistUpdate' },
      { action: 'verifyLocalContentAccess' },
      { action: 'verifyLocalContentAccess' },
    ]);
    assert.doesNotMatch(JSON.stringify(runtimeMessages), /juego/);
    assert.ok(elements.get('request-status')?.classes.has('success'));
    assert.deepEqual(navigations, []);
  });

  void test('sends the file:// rule through the direct native runtime branch', async () => {
    clearBlockedPageGlobals();

    const { elements, fetchBodies } = installSubmitFixture({
      blockedDomain: 'juego.html',
      error: 'LOCAL_CONTENT_NOT_ALLOWED',
      nativeSubmit: true,
      statusPayloads: [{ success: true, status: 'approved', domain: 'file://' }],
      localContentResponses: [{ success: true, allowed: true }],
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() =>
      (elements.get('request-status')?.textContent ?? '').includes('Open the file again')
    );

    assert.deepEqual(fetchBodies, [
      {
        client_version: '2.0.0-test',
        domain: 'file://',
        error_type: 'LOCAL_CONTENT_NOT_ALLOWED',
        hostname: 'lab-pc-01',
        reason: 'needed for class',
        token: 'machine-token',
      },
    ]);
  });

  void test('tells the student to wait when an approved local-file permission has not arrived', async () => {
    clearBlockedPageGlobals();

    const originalDateNow = Date.now;
    let now = 1_000;
    Date.now = (): number => {
      now += 31_000;
      return now;
    };

    try {
      const { elements, navigations } = installSubmitFixture({
        blockedDomain: 'juego.html',
        error: 'LOCAL_CONTENT_NOT_ALLOWED',
        statusPayloads: [{ success: true, status: 'approved', domain: 'file://' }],
        localContentResponses: [],
      });

      main();
      elements.get('submit-unblock-request')?.click();
      for (let i = 0; i < 20; i += 1) {
        await waitForAsyncHandlers();
      }

      assert.match(elements.get('request-status')?.textContent ?? '', /has not arrived/);
      assert.ok(elements.get('request-status')?.classes.has('pending'));
      assert.deepEqual(navigations, []);
    } finally {
      Date.now = originalDateNow;
    }
  });

  void test('requests localhost for a local-network address blocked by the localhost rule', async () => {
    clearBlockedPageGlobals();

    const { elements, runtimeMessages } = installSubmitFixture({
      blockedDomain: '192.168.1.10',
      error: 'LOOPBACK_NOT_ALLOWED:192.168.1.10',
      submitPayload: { success: true, status: 'pending' },
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => runtimeMessages.length > 0);

    assert.equal((runtimeMessages[0] as { domain?: string }).domain, 'localhost');
  });

  void test('keeps visible rejection state without navigation', async () => {
    clearBlockedPageGlobals();

    const { elements, navigations } = installSubmitFixture({
      statusPayloads: [{ success: true, status: 'rejected', domain: 'blocked.example' }],
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => (elements.get('request-status')?.textContent ?? '').includes('rejected'));

    assert.deepEqual(navigations, []);
    assert.ok(elements.get('request-status')?.classes.has('error'));
  });

  void test('preserves pending submissions without an id as sent state', async () => {
    clearBlockedPageGlobals();

    const { elements, fetchUrls, navigations } = installSubmitFixture({
      submitPayload: { success: true, status: 'pending' },
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() =>
      (elements.get('request-status')?.textContent ?? '').includes('remains pending')
    );

    assert.deepEqual(fetchUrls, []);
    assert.deepEqual(navigations, []);
    assert.ok(elements.get('request-status')?.classes.has('success'));
  });

  void test('keeps visible pending timeout state after 60 minutes without navigation', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const session = new Map<string, string>();
      const { elements, fetchUrls, navigations } = installSubmitFixture({
        clock,
        session,
        statusResponses: [pendingStatus],
      });

      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() =>
        (elements.get('request-status')?.textContent ?? '').includes('still pending')
      );

      assert.equal(clock.elapsed(), 3_600_000);
      assert.ok(fetchUrls.length > 200 && fetchUrls.length < 250, String(fetchUrls.length));
      assert.deepEqual(navigations, []);
      assert.ok(elements.get('request-status')?.classes.has('pending'));
      assert.equal(elements.get('submit-unblock-request')?.disabled, false);
      assert.equal(session.size, 0);
    } finally {
      clock.restore();
    }
  });

  void test('opens the page when the approval arrives after 54 seconds', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const { elements, navigations } = installSubmitFixture({
        clock,
        statusResponses: [
          (): Response => (clock.elapsed() < 54_000 ? pendingStatus() : approvedStatus()),
        ],
      });

      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => navigations.length > 0);

      assert.deepEqual(navigations, ['https://blocked.example/lesson']);
      assert.ok(clock.elapsed() >= 54_000 && clock.elapsed() <= 72_000);
    } finally {
      clock.restore();
    }
  });

  void test('keeps waiting through rate limiting, server errors and network errors', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const { elements, navigations } = installSubmitFixture({
        clock,
        statusResponses: [
          pendingStatus,
          statusReply({ success: false, error: 'Too many requests' }, 429, { 'Retry-After': '9' }),
          statusReply({ success: false }, 503),
          (): Response => {
            throw new TypeError('NetworkError when attempting to fetch resource.');
          },
          approvedStatus,
        ],
      });

      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => navigations.length > 0);

      assert.deepEqual(navigations, ['https://blocked.example/lesson']);
    } finally {
      clock.restore();
    }
  });

  void test('opens the page once the computer allows it, without waiting for the server', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const { elements, fetchUrls, navigations } = installSubmitFixture({
        clock,
        statusResponses: [pendingStatus],
        verify: () => localAnswer(clock.elapsed() >= 6_000),
        policyVersion: () => (clock.elapsed() >= 6_000 ? 'v2' : 'v1'),
      });

      // Before the second server check is due.
      clock.holdAt(14_000);
      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => navigations.length > 0);

      assert.deepEqual(navigations, ['https://blocked.example/lesson']);
      assert.equal(fetchUrls.length, 1);
    } finally {
      clock.restore();
    }
  });

  void test('does not navigate on a host that was already allowed when the wait started', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const { elements, fetchUrls, navigations, runtimeMessages } = installSubmitFixture({
        clock,
        statusResponses: [pendingStatus],
      });

      clock.holdAt(300_000);
      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => clock.isHeld());

      assert.deepEqual(navigations, []);
      assert.equal(countActions(runtimeMessages, 'verifyDomains'), 1);
      assert.equal(countActions(runtimeMessages, 'triggerWhitelistUpdate'), 0);
      assert.ok(fetchUrls.length <= 26, String(fetchUrls.length));
      clock.freeze();
    } finally {
      clock.restore();
    }
  });

  for (const [name, changesAt, checks] of [
    ['one local check in 10 minutes without policy changes', Number.POSITIVE_INFINITY, 1],
    ['one more local check, and no navigation, after an unrelated change', 20_000, 2],
  ] as const) {
    void test(`makes ${name}`, async () => {
      clearBlockedPageGlobals();
      const clock = installFakeClock();

      try {
        const { elements, navigations, runtimeMessages } = installSubmitFixture({
          clock,
          statusResponses: [pendingStatus],
          verify: () => localAnswer(false),
          policyVersion: () => (clock.elapsed() >= changesAt ? 'v2' : 'v1'),
        });

        clock.holdAt(600_000);
        main();
        elements.get('submit-unblock-request')?.click();
        await flushUntil(() => clock.isHeld());

        assert.equal(countActions(runtimeMessages, 'verifyDomains'), checks);
        assert.ok(countActions(runtimeMessages, 'getLocalPolicyVersion') >= 300);
        assert.deepEqual(navigations, []);
        clock.freeze();
      } finally {
        clock.restore();
      }
    });
  }

  void test('relies on the server while the policy version is unavailable', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const { elements, navigations, runtimeMessages } = installSubmitFixture({
        clock,
        statusResponses: [pendingStatus, pendingStatus, approvedStatus],
        verify: () => localAnswer(countActions(runtimeMessages, 'triggerWhitelistUpdate') > 0),
        policyVersion: () => null,
      });

      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => navigations.length > 0);

      assert.deepEqual(navigations, ['https://blocked.example/lesson']);
      // The first look, and the verification after the approval.
      assert.equal(countActions(runtimeMessages, 'verifyDomains'), 2);
    } finally {
      clock.restore();
    }
  });

  void test('does not take a whitelisted answer without embeddedOnly as allowed', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const { elements, navigations, runtimeMessages } = installSubmitFixture({
        clock,
        statusResponses: [pendingStatus],
        verify: () =>
          clock.elapsed() < 6_000
            ? localAnswer(false)
            : Promise.resolve({
                success: true,
                results: [{ domain: 'blocked.example', inWhitelist: true }],
              }),
        policyVersion: () => (clock.elapsed() >= 6_000 ? 'v2' : 'v1'),
      });

      clock.holdAt(60_000);
      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => clock.isHeld());

      assert.deepEqual(navigations, []);
      assert.equal(countActions(runtimeMessages, 'triggerWhitelistUpdate'), 0);
      // The first look, then 6 at the new version.
      assert.equal(countActions(runtimeMessages, 'verifyDomains'), 7);
      clock.freeze();
    } finally {
      clock.restore();
    }
  });

  void test('still opens the page through the server when the local check always fails', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const { elements, navigations, runtimeMessages } = installSubmitFixture({
        clock,
        statusResponses: [pendingStatus, pendingStatus, approvedStatus],
        verify: () =>
          countActions(runtimeMessages, 'triggerWhitelistUpdate') > 0
            ? localAnswer(true)
            : Promise.reject(new Error('native host unavailable')),
      });

      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => navigations.length > 0);

      assert.deepEqual(navigations, ['https://blocked.example/lesson']);
      // The first look, 5 repeats, and the verification after the approval.
      assert.equal(countActions(runtimeMessages, 'verifyDomains'), 7);
    } finally {
      clock.restore();
    }
  });

  void test('navigates once when both signals arrive at the same moment', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const { elements, navigations, runtimeMessages } = installSubmitFixture({
        clock,
        statusResponses: [
          (): Response => (clock.elapsed() < 14_000 ? pendingStatus() : approvedStatus()),
        ],
        verify: () => localAnswer(clock.elapsed() >= 14_000),
        policyVersion: () => (clock.elapsed() >= 14_000 ? 'v2' : 'v1'),
      });

      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => navigations.length > 0);
      await flushTurns(30);

      assert.deepEqual(navigations, ['https://blocked.example/lesson']);
      assert.equal(countActions(runtimeMessages, 'triggerWhitelistUpdate'), 1);
    } finally {
      clock.restore();
    }
  });

  void test('stops the local check when the request is rejected', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const { elements, navigations, runtimeMessages } = installSubmitFixture({
        clock,
        statusResponses: [pendingStatus, statusReply({ success: true, status: 'rejected' })],
        verify: () => localAnswer(false),
        policyVersion: () => `v${clock.elapsed().toString()}`,
      });

      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() =>
        (elements.get('request-status')?.textContent ?? '').includes('rejected')
      );
      const checks = countActions(runtimeMessages, 'verifyDomains');
      await flushTurns(30);

      assert.ok(checks > 1);
      assert.equal(countActions(runtimeMessages, 'verifyDomains'), checks);
      assert.deepEqual(navigations, []);
    } finally {
      clock.restore();
    }
  });

  for (const [name, answer] of [
    ['a deleted request', statusReply({ success: false, error: 'Request not found' }, 404)],
    ['an unsuccessful payload', statusReply({ success: false, error: 'Request not found' })],
  ] as const) {
    void test(`stops waiting on ${name} and does not resume it`, async () => {
      clearBlockedPageGlobals();
      const clock = installFakeClock();

      try {
        const session = new Map<string, string>();
        const first = installSubmitFixture({
          clock,
          session,
          statusResponses: [answer, approvedStatus],
        });

        main();
        first.elements.get('submit-unblock-request')?.click();
        await flushUntil(
          () => first.elements.get('request-status')?.textContent === 'Request not found'
        );
        await flushTurns(10);

        assert.equal(first.fetchUrls.length, 1);
        assert.equal(first.elements.get('submit-unblock-request')?.disabled, false);
        await assertNoResume(clock, session);
      } finally {
        clock.restore();
      }
    });
  }

  void test('keeps the button disabled and ignores clicks while waiting', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const { elements, fetchUrls, runtimeMessages } = installSubmitFixture({
        clock,
        statusResponses: [pendingStatus],
      });

      clock.holdAt(60_000);
      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => clock.isHeld());
      assert.equal(elements.get('submit-unblock-request')?.disabled, true);
      elements.get('submit-unblock-request')?.click();
      await flushTurns(10);

      assert.ok(fetchUrls.length > 1);
      assert.equal(countActions(runtimeMessages, 'submitBlockedDomainRequest'), 1);
    } finally {
      clock.restore();
    }
  });

  void test('resumes the wait after a reload and opens the page on approval', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const session = new Map<string, string>();
      await submitAndLeave(clock, session);
      // Longer than the lifetime of the stored status text.
      clock.advance(300_000);

      const reloaded = installSubmitFixture({
        clock,
        session,
        originalUrl: 'https://blocked.example/other?y=2',
        statusResponses: [pendingStatus, pendingStatus, approvedStatus],
      });
      main();

      assert.equal(reloaded.elements.get('submit-unblock-request')?.disabled, true);
      assert.match(
        reloaded.elements.get('request-status')?.textContent ?? '',
        /Waiting for approval/
      );
      reloaded.elements.get('submit-unblock-request')?.click();
      await flushUntil(() => reloaded.navigations.length > 0);

      assert.deepEqual(reloaded.navigations, ['https://blocked.example/other?y=2']);
      assert.deepEqual(
        reloaded.runtimeMessages.map((entry) => (entry as { action?: string }).action),
        [
          'getBlockedPageContext',
          'getLocalPolicyVersion',
          'verifyDomains',
          'triggerWhitelistUpdate',
          'verifyDomains',
        ]
      );
      assert.ok(reloaded.fetchUrls.every((url) => url.endsWith('/api/requests/status/request-1')));
      await assertNoResume(clock, session);
    } finally {
      clock.restore();
    }
  });

  void test('resumes with the requested domain when there is no original URL', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const session = new Map<string, string>();
      const loopback = { blockedDomain: '127.0.0.1', error: 'LOOPBACK_NOT_ALLOWED:127.0.0.1' };
      await submitAndLeave(clock, session, {
        ...loopback,
        submitPayload: { success: true, id: 'request-1', status: 'pending', domain: 'localhost' },
      });

      const reloaded = installSubmitFixture({
        ...loopback,
        clock,
        session,
        originalUrl: '',
        statusResponses: [statusReply({ success: true, status: 'approved' })],
        verifyResponse: { success: true, results: [{ domain: 'localhost', inWhitelist: true }] },
      });
      main();
      await flushUntil(() => reloaded.navigations.length > 0);

      assert.deepEqual(reloaded.navigations, ['http://localhost/']);
    } finally {
      clock.restore();
    }
  });

  void test('does not let the background restore overwrite a resumed wait', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const session = new Map<string, string>();
      await submitAndLeave(clock, session, { error: 'OPENPATH_NATIVE_POLICY_BLOCKED' });

      const reloaded = installSubmitFixture({
        clock,
        session,
        error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
        statusResponses: [pendingStatus],
      });
      clock.holdAt(clock.elapsed() + 60_000);
      main();
      await flushUntil(() => clock.isHeld());

      assert.equal(
        countActions(reloaded.runtimeMessages, 'getRecentBlockedDomainRequestStatus'),
        0
      );
      assert.match(
        reloaded.elements.get('request-status')?.textContent ?? '',
        /Waiting for approval/
      );
    } finally {
      clock.restore();
    }
  });

  void test('resumes a local-file request with the local-content flow', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const session = new Map<string, string>();
      const local = { blockedDomain: 'juego.html', error: 'LOCAL_CONTENT_NOT_ALLOWED' };
      await submitAndLeave(clock, session, local);

      const reloaded = installSubmitFixture({
        ...local,
        clock,
        session,
        localContentResponses: [{ success: true, allowed: true }],
      });
      main();
      await flushUntil(() =>
        (reloaded.elements.get('request-status')?.textContent ?? '').includes('Open the file again')
      );

      assert.deepEqual(reloaded.runtimeMessages, [
        { action: 'triggerWhitelistUpdate' },
        { action: 'verifyLocalContentAccess' },
      ]);
      assert.deepEqual(reloaded.navigations, []);
    } finally {
      clock.restore();
    }
  });

  for (const status of ['rejected', 'approved'] as const) {
    void test(`does not resume a request that was already ${status}`, async () => {
      clearBlockedPageGlobals();
      const clock = installFakeClock();

      try {
        const session = new Map<string, string>();
        const first = installSubmitFixture({
          clock,
          session,
          statusResponses: [statusReply({ success: true, status })],
        });
        main();
        first.elements.get('submit-unblock-request')?.click();
        await flushUntil(
          () =>
            first.fetchUrls.length > 0 &&
            first.elements.get('submit-unblock-request')?.disabled === false
        );

        await assertNoResume(clock, session);
      } finally {
        clock.restore();
      }
    });
  }

  void test('does not resume a request submitted more than 60 minutes ago', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const session = new Map<string, string>();
      await submitAndLeave(clock, session);
      clock.advance(3_600_000);

      await assertNoResume(clock, session);
      assert.equal(session.size, 0);
    } finally {
      clock.restore();
    }
  });

  void test('does not resume on a tampered native host page', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const session = new Map<string, string>();
      await submitAndLeave(clock, session);

      const tampered = installSubmitFixture({ clock, session, error: 'NATIVE_HOST_TAMPERED' });
      main();
      await flushTurns(10);

      assert.deepEqual(tampered.fetchUrls, []);
      assert.deepEqual(tampered.runtimeMessages, []);
    } finally {
      clock.restore();
    }
  });

  void test('keeps visible local verify failure without navigation', async () => {
    clearBlockedPageGlobals();

    const { elements, navigations } = installSubmitFixture({
      verifyResponse: {
        success: true,
        results: [{ domain: 'blocked.example', inWhitelist: false }],
      },
      statusPayloads: [{ success: true, status: 'approved', domain: 'blocked.example' }],
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() =>
      (elements.get('request-status')?.textContent ?? '').includes('still does not allow')
    );

    assert.deepEqual(navigations, []);
    assert.ok(elements.get('request-status')?.classes.has('error'));
  });

  void test('reloads after a family approval of the blocked host', async () => {
    clearBlockedPageGlobals();

    const { elements, navigations, runtimeMessages } = installSubmitFixture({
      blockedDomain: 'es.wikipedia.org',
      originalUrl: 'https://es.wikipedia.org/wiki/Aula',
      statusPayloads: [{ success: true, status: 'approved', domain: 'es.wikipedia.org' }],
      verifyResponse: {
        success: true,
        results: [
          { domain: 'es.wikipedia.org', inWhitelist: false },
          { domain: 'wikipedia.org', inWhitelist: true },
        ],
      },
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => navigations.length > 0);

    assert.deepEqual(
      runtimeMessages.find(
        (message) => (message as { action?: string }).action === 'triggerWhitelistUpdate'
      ),
      { action: 'triggerWhitelistUpdate', domains: ['es.wikipedia.org'] }
    );
    assert.deepEqual(
      runtimeMessages.find(
        (message) => (message as { action?: string }).action === 'verifyDomains'
      ),
      { action: 'verifyDomains', domains: ['es.wikipedia.org', 'wikipedia.org'] }
    );
    assert.deepEqual(navigations, ['https://es.wikipedia.org/wiki/Aula']);
  });

  void test('reloads after an exact-host approval', async () => {
    clearBlockedPageGlobals();

    const { elements, navigations, runtimeMessages } = installSubmitFixture({
      blockedDomain: 'es.wikipedia.org',
      originalUrl: 'https://es.wikipedia.org/wiki/Aula',
      statusPayloads: [{ success: true, status: 'approved', domain: 'es.wikipedia.org' }],
      verifyResponse: {
        success: true,
        results: [{ domain: 'es.wikipedia.org', inWhitelist: true }],
      },
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => navigations.length > 0);

    assert.deepEqual(
      runtimeMessages.find(
        (message) => (message as { action?: string }).action === 'triggerWhitelistUpdate'
      ),
      { action: 'triggerWhitelistUpdate', domains: ['es.wikipedia.org'] }
    );
    assert.deepEqual(navigations, ['https://es.wikipedia.org/wiki/Aula']);
  });

  void test('verifies the ancestors of a view-source destination too', async () => {
    clearBlockedPageGlobals();

    const { elements, runtimeMessages } = installSubmitFixture({
      blockedDomain: 'es.wikipedia.org',
      originalUrl: 'view-source:https://lessons.other-7d2.example/wiki',
      statusPayloads: [{ success: true, status: 'approved', domain: 'es.wikipedia.org' }],
      verifyResponse: {
        success: true,
        results: [{ domain: 'es.wikipedia.org', inWhitelist: true }],
      },
    });
    const verifications = (): unknown[] =>
      runtimeMessages.filter(
        (message) => (message as { action?: string }).action === 'verifyDomains'
      );

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => verifications().length > 0);

    assert.deepEqual(verifications()[0], {
      action: 'verifyDomains',
      domains: [
        'es.wikipedia.org',
        'wikipedia.org',
        'lessons.other-7d2.example',
        'other-7d2.example',
      ],
    });
  });

  void test('explains an embedded-only block and requests that domain', async () => {
    clearBlockedPageGlobals();

    const { elements, message, runtimeMessages } = installSubmitFixture({
      blockedDomain: 'dep-2b7e.example',
      error: 'EMBEDDED_ONLY_NAVIGATION',
      submitPayload: { success: true, status: 'pending' },
    });

    main();
    assert.equal(
      message.textContent,
      'This site is only used inside other pages, so you cannot open it directly. If you need it, you can request a review. The request will remain pending until it is approved.'
    );
    assert.equal(elements.get('blocked-error')?.textContent, 'EMBEDDED_ONLY_NAVIGATION');
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => runtimeMessages.length > 0);

    assert.deepEqual(runtimeMessages[0], {
      action: 'submitBlockedDomainRequest',
      domain: 'dep-2b7e.example',
      reason: 'needed for class',
      error: 'EMBEDDED_ONLY_NAVIGATION',
    });
  });

  for (const [name, results] of [
    ['', [{ domain: 'app.dep-3c8f.example', inWhitelist: true, embeddedOnly: true }]],
    [
      ' even with an allowed ancestor',
      [
        { domain: 'app.dep-3c8f.example', inWhitelist: true, embeddedOnly: true },
        { domain: 'dep-3c8f.example', inWhitelist: true, embeddedOnly: false },
      ],
    ],
  ] as const) {
    void test(`gives up after a bounded time on a still embedded-only host${name}`, async () => {
      clearBlockedPageGlobals();
      const originalDateNow = Date.now;
      let now = 1_000;
      Date.now = (): number => {
        now += 1_000;
        return now;
      };

      try {
        const { elements, navigations, runtimeMessages } = installSubmitFixture({
          blockedDomain: 'app.dep-3c8f.example',
          error: 'EMBEDDED_ONLY_NAVIGATION',
          verifyResponse: { success: true, results },
        });
        const count = (action: string): number =>
          runtimeMessages.filter((entry) => (entry as { action?: string }).action === action)
            .length;

        main();
        elements.get('submit-unblock-request')?.click();
        await waitUntil(
          () =>
            (elements.get('request-status')?.textContent ?? '').includes('still does not allow'),
          // Counted on the mocked clock, which advances on every read.
          500_000
        );
        const verifications = count('verifyDomains');
        await new Promise((resolve) => setTimeout(resolve, 20));

        assert.ok(verifications > 1 && verifications <= 60, String(verifications));
        assert.equal(count('verifyDomains'), verifications);
        assert.equal(count('triggerWhitelistUpdate'), 1);
        assert.deepEqual(navigations, []);
        assert.ok(elements.get('request-status')?.classes.has('error'));
      } finally {
        Date.now = originalDateNow;
      }
    });
  }

  void test('opens the page once the host stops being embedded-only', async () => {
    clearBlockedPageGlobals();
    const answer = (embeddedOnly: boolean): unknown => ({
      success: true,
      results: [{ domain: 'dep-4d9a.example', inWhitelist: true, embeddedOnly }],
    });

    const { elements, navigations } = installSubmitFixture({
      blockedDomain: 'dep-4d9a.example',
      error: 'EMBEDDED_ONLY_NAVIGATION',
      verifyResponses: [answer(true), answer(true), answer(true), answer(false)],
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => navigations.length > 0);

    assert.deepEqual(navigations, ['https://dep-4d9a.example/lesson']);
  });

  void test('keeps waiting on an embedded-only destination whose originalUrl has a trailing dot', async () => {
    clearBlockedPageGlobals();
    const answer = (embeddedOnly: boolean): unknown => ({
      success: true,
      results: [
        { domain: 'app.dep-trail.example', inWhitelist: true, embeddedOnly },
        { domain: 'dep-trail.example', inWhitelist: true, embeddedOnly: false },
      ],
    });

    const { elements, navigations } = installSubmitFixture({
      blockedDomain: 'dep-trail.example',
      originalUrl: 'https://app.dep-trail.example./lesson',
      error: 'EMBEDDED_ONLY_NAVIGATION',
      verifyResponses: [answer(true), answer(true), answer(false)],
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => navigations.length > 0);

    assert.deepEqual(navigations, ['https://app.dep-trail.example./lesson']);
  });

  void test('opens the page, not its source, after approving a view-source load', async () => {
    clearBlockedPageGlobals();

    const { elements, navigations } = installSubmitFixture({
      blockedDomain: 'dep-5e1b.example',
      originalUrl: 'view-source:https://dep-5e1b.example/page',
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => navigations.length > 0);

    assert.deepEqual(navigations, ['https://dep-5e1b.example/page']);
  });

  void test('opens the article, not Reader View, after approving a Reader View load', async () => {
    clearBlockedPageGlobals();

    const { elements, navigations } = installSubmitFixture({
      blockedDomain: 'dep-5e2c.example',
      originalUrl: `about:reader?url=${encodeURIComponent('https://dep-5e2c.example/page')}`,
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() => navigations.length > 0);

    assert.deepEqual(navigations, ['https://dep-5e2c.example/page']);
  });

  void test('still errors when no ancestor is allowed', async () => {
    clearBlockedPageGlobals();

    const { elements, navigations, runtimeMessages } = installSubmitFixture({
      blockedDomain: 'es.wikipedia.org',
      originalUrl: 'https://es.wikipedia.org/wiki/Aula',
      statusPayloads: [{ success: true, status: 'approved', domain: 'es.wikipedia.org' }],
      verifyResponse: {
        success: true,
        results: [
          { domain: 'es.wikipedia.org', inWhitelist: false },
          { domain: 'wikipedia.org', inWhitelist: false },
        ],
      },
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await waitUntil(() =>
      (elements.get('request-status')?.textContent ?? '').includes('still does not allow')
    );

    assert.deepEqual(navigations, []);
    assert.deepEqual(
      runtimeMessages.find(
        (message) => (message as { action?: string }).action === 'verifyDomains'
      ),
      { action: 'verifyDomains', domains: ['es.wikipedia.org', 'wikipedia.org'] }
    );
  });

  void test('shows tamper message and hides unblock form on NATIVE_HOST_TAMPERED', () => {
    const { elements } = installSubmitFixture({
      blockedDomain: 'example.edu',
      error: 'NATIVE_HOST_TAMPERED',
    });

    main();

    assert.equal(elements.get('blocked-domain')?.textContent, 'example.edu');
    assert.equal(elements.get('request-reason')?.hidden, true);
    assert.equal(elements.get('request-reason')?.disabled, true);
    assert.equal(elements.get('submit-unblock-request')?.hidden, true);
    assert.equal(elements.get('submit-unblock-request')?.disabled, true);
    assert.ok((elements.get('blocked-error')?.textContent ?? '').length > 0);
  });
});

/** Bounded by event loop turns, so that it does not depend on the faked clock. */
async function flushUntil(predicate: () => boolean, maxTurns = 5_000): Promise<void> {
  for (let turn = 0; turn < maxTurns; turn += 1) {
    if (predicate()) {
      return;
    }
    await waitForAsyncHandlers();
  }

  throw new Error('Timed out waiting for blocked page async handlers');
}

async function flushTurns(turns: number): Promise<void> {
  for (let turn = 0; turn < turns; turn += 1) {
    await waitForAsyncHandlers();
  }
}

function statusReply(
  payload: unknown,
  status = 200,
  headers: Record<string, string> = {}
): () => Response {
  return () => new Response(JSON.stringify(payload), { status, headers });
}

const pendingStatus = statusReply({ success: true, status: 'pending' });
const approvedStatus = statusReply({
  success: true,
  status: 'approved',
  domain: 'blocked.example',
});

function localAnswer(allowed: boolean): Promise<unknown> {
  return Promise.resolve({
    success: true,
    results: [{ domain: 'blocked.example', inWhitelist: allowed, embeddedOnly: false }],
  });
}

function countActions(messages: unknown[], action: string): number {
  return messages.filter((entry) => (entry as { action?: string }).action === action).length;
}

/** Submits a request that is still pending when the page goes away. */
async function submitAndLeave(
  clock: FakeClock,
  session: Map<string, string>,
  options: Partial<Parameters<typeof installSubmitFixture>[0]> = {}
): Promise<void> {
  const page = installSubmitFixture({
    ...options,
    clock,
    session,
    statusResponses: [pendingStatus],
  });
  clock.holdAt(clock.elapsed());
  main();
  page.elements.get('submit-unblock-request')?.click();
  await flushUntil(() => page.fetchUrls.length > 0 && clock.isHeld());
  clock.freeze();
  clock.holdAt(Number.POSITIVE_INFINITY);
}

async function assertNoResume(clock: FakeClock, session: Map<string, string>): Promise<void> {
  const reloaded = installSubmitFixture({ clock, session, statusResponses: [approvedStatus] });
  main();
  await flushTurns(10);

  assert.deepEqual(reloaded.fetchUrls, []);
  assert.deepEqual(reloaded.navigations, []);
}

function installSubmitFixture(options: {
  blockedDomain?: string;
  error?: string;
  nativeSubmit?: boolean;
  originalUrl?: string;
  submitPayload?: unknown;
  statusPayloads?: unknown[];
  verifyResponse?: unknown;
  verifyResponses?: unknown[];
  localContentResponses?: unknown[];
  clock?: FakeClock;
  session?: Map<string, string>;
  /** The last one repeats once the list is exhausted. */
  statusResponses?: (() => Response)[];
  verify?: () => Promise<unknown>;
  /** The computer's policy version; `null` when it cannot be read. */
  policyVersion?: () => string | null;
  /** What the background remembers as the latest request for the domain. */
  backgroundRequestStatus?: unknown;
}): {
  elements: Map<string, MockElement>;
  fetchBodies: unknown[];
  fetchUrls: string[];
  message: MockElement;
  navigations: string[];
  runtimeMessages: unknown[];
  dispatchWindowEvent: (type: string, event?: Record<string, unknown>) => void;
} {
  const blockedDomain = options.blockedDomain ?? 'blocked.example';
  const error = options.error ?? 'WINDOWS_CANARY';
  const originalUrl = options.originalUrl ?? `https://${blockedDomain}/lesson`;
  const message = new MockElement();
  const fetchBodies: unknown[] = [];
  const elements = new Map(
    [
      'blocked-domain',
      'blocked-error',
      'blocked-origin',
      'copy-feedback',
      'go-back',
      'copy-domain',
      'request-reason',
      'request-status',
      'submit-unblock-request',
    ].map((id) => [id, new MockElement()])
  );
  const reasonInput = elements.get('request-reason');
  if (!reasonInput) {
    throw new Error('request-reason fixture missing');
  }
  reasonInput.value = 'needed for class';

  const fetchUrls: string[] = [];
  const navigations: string[] = [];
  const runtimeMessages: unknown[] = [];
  const statusPayloads = [...(options.statusPayloads ?? [])];
  const localContentResponses = [...(options.localContentResponses ?? [])];
  const verifyResponses = [...(options.verifyResponses ?? [])];
  const statusResponses = [...(options.statusResponses ?? [])];
  const session = options.session;
  const windowEventListeners = new Map<string, ((event: unknown) => void)[]>();

  Object.defineProperties(globalThis, {
    browser: {
      configurable: true,
      value: {
        permissions: {
          contains: () => Promise.resolve(true),
        },
        runtime: {
          ...(options.nativeSubmit
            ? {
                getManifest: (): { version: string } => ({ version: '2.0.0-test' }),
                sendNativeMessage: (_hostName: string, message: unknown): Promise<unknown> => {
                  const action = (message as { action?: string }).action;
                  if (action === 'get-config') {
                    return Promise.resolve({
                      success: true,
                      requestApiUrl: 'https://api.example',
                      fallbackApiUrls: [],
                      enableRequests: true,
                    });
                  }
                  if (action === 'get-hostname') {
                    return Promise.resolve({ success: true, hostname: 'lab-pc-01' });
                  }
                  if (action === 'get-machine-token') {
                    return Promise.resolve({ success: true, token: 'machine-token' });
                  }
                  return Promise.resolve({ success: true });
                },
              }
            : {}),
          sendMessage: (message: unknown) => {
            runtimeMessages.push(message);
            const action = (message as { action?: string }).action;
            if (action === 'submitBlockedDomainRequest') {
              return Promise.resolve(
                options.submitPayload ?? {
                  success: true,
                  id: 'request-1',
                  status: 'pending',
                  domain: blockedDomain,
                }
              );
            }
            if (action === 'getBlockedPageContext') {
              return Promise.resolve({
                success: true,
                context: { originalUrl },
              });
            }
            if (action === 'getLocalPolicyVersion') {
              const version = options.policyVersion ? options.policyVersion() : 'v1';
              return Promise.resolve(
                version === null ? { success: false } : { success: true, version }
              );
            }
            if (action === 'verifyDomains') {
              if (options.verify) {
                return options.verify();
              }
              return Promise.resolve(
                verifyResponses.shift() ??
                  options.verifyResponse ?? {
                    success: true,
                    results: [{ domain: blockedDomain, inWhitelist: true, embeddedOnly: false }],
                  }
              );
            }
            if (action === 'verifyLocalContentAccess') {
              return Promise.resolve(
                localContentResponses.shift() ?? { success: true, allowed: false }
              );
            }
            if (action === 'getRecentBlockedDomainRequestStatus') {
              return Promise.resolve({
                success: true,
                request: options.backgroundRequestStatus ?? null,
              });
            }
            return Promise.resolve({ success: true });
          },
        },
        storage: {
          local: {
            get: () =>
              Promise.resolve({
                config: {
                  requestApiUrl: 'https://api.example',
                  fallbackApiUrls: [],
                  enableRequests: true,
                },
              }),
          },
          sync: {
            get: () => Promise.resolve({}),
          },
        },
      },
    },
    document: {
      configurable: true,
      value: {
        getElementById: (id: string): MockElement | null => elements.get(id) ?? null,
        getElementsByClassName: (
          className: string
        ): { item: (index: number) => MockElement | null } => ({
          item: (index: number): MockElement | null =>
            className === 'message' && index === 0 ? message : null,
        }),
      },
    },
    fetch: {
      configurable: true,
      value: (url: string, init?: RequestInit) => {
        if (options.nativeSubmit && url.endsWith('/api/requests/submit')) {
          fetchBodies.push(typeof init?.body === 'string' ? JSON.parse(init.body) : {});
          return Promise.resolve(
            new Response(JSON.stringify({ success: true, id: 'request-1', status: 'pending' }), {
              status: 200,
              headers: { 'Content-Type': 'application/json' },
            })
          );
        }
        fetchUrls.push(url);
        const statusResponse =
          statusResponses.length > 1 ? statusResponses.shift() : statusResponses[0];
        if (statusResponse) {
          return Promise.resolve().then(statusResponse);
        }
        const payload = statusPayloads.shift() ?? {
          success: true,
          status: 'approved',
          domain: blockedDomain,
        };
        return Promise.resolve(
          new Response(JSON.stringify(payload), {
            status: 200,
            headers: { 'Content-Type': 'application/json' },
          })
        );
      },
    },
    navigator: {
      configurable: true,
      value: {
        clipboard: {
          writeText: (): Promise<void> => Promise.resolve(),
        },
      },
    },
    window: {
      configurable: true,
      value: {
        addEventListener: (type: string, listener: (event: unknown) => void): void => {
          const listeners = windowEventListeners.get(type) ?? [];
          listeners.push(listener);
          windowEventListeners.set(type, listeners);
        },
        removeEventListener: (type: string, listener: (event: unknown) => void): void => {
          const listeners = windowEventListeners.get(type) ?? [];
          windowEventListeners.set(
            type,
            listeners.filter((candidate) => candidate !== listener)
          );
        },
        history: { length: 1, back: (): void => undefined },
        location: {
          replace: (url: string): void => {
            navigations.push(url);
          },
          search: `?domain=${encodeURIComponent(blockedDomain)}&error=${encodeURIComponent(error)}`,
        },
        sessionStorage: {
          getItem: (key: string): string | null => session?.get(key) ?? null,
          removeItem: (key: string): void => {
            session?.delete(key);
          },
          setItem: (key: string, value: string): void => {
            session?.set(key, value);
          },
        },
        setTimeout:
          options.clock?.setTimeout ??
          ((listener: () => void): ReturnType<typeof setTimeout> => setTimeout(listener, 0)),
      },
    },
  });

  const dispatchWindowEvent = (type: string, event: Record<string, unknown> = {}): void => {
    for (const listener of windowEventListeners.get(type) ?? []) {
      listener({ type, ...event });
    }
  };

  return {
    elements,
    fetchBodies,
    fetchUrls,
    message,
    navigations,
    runtimeMessages,
    dispatchWindowEvent,
  };
}

/** Gives the page a back entry and records the use of `history.back()`. */
function recordHistoryBack(): { count: number } {
  const back = { count: 0 };
  Object.assign((globalThis as unknown as { window: object }).window, {
    history: {
      length: 2,
      back: (): void => {
        back.count += 1;
      },
    },
  });
  return back;
}

void describe('blocked page destination after approval', () => {
  afterEach(() => {
    clearBlockedPageGlobals();
  });

  void test('opens the bare domain over http when no address was saved', async () => {
    const { elements, navigations } = installSubmitFixture({ originalUrl: '' });

    main();
    elements.get('submit-unblock-request')?.click();
    await flushUntil(() => navigations.length > 0);

    assert.deepEqual(navigations, ['http://blocked.example/']);
  });

  void test('goes back through history before the request is approved', async () => {
    const clock = installFakeClock();
    const { elements, fetchUrls, navigations } = installSubmitFixture({
      clock,
      statusResponses: [pendingStatus],
    });
    const back = recordHistoryBack();
    clock.holdAt(clock.elapsed());

    main();
    elements.get('submit-unblock-request')?.click();
    await flushUntil(() => fetchUrls.length > 0 && clock.isHeld());
    elements.get('go-back')?.click();

    assert.equal(back.count, 1);
    assert.deepEqual(navigations, []);
    clock.freeze();
    clock.holdAt(Number.POSITIVE_INFINITY);
  });

  void test('shows and saves the approved status instead of the pending one', async () => {
    const session = new Map<string, string>();
    const { elements, navigations } = installSubmitFixture({ session });

    main();
    elements.get('submit-unblock-request')?.click();
    await flushUntil(() => navigations.length > 0);

    assert.equal(
      elements.get('request-status')?.textContent,
      'Request approved. You can open the site now.'
    );
    assert.ok(elements.get('request-status')?.classes.has('success'));
    const saved = JSON.parse(
      session.get('openpath:blocked-request-status:blocked.example') ?? '{}'
    ) as { text?: unknown; type?: unknown; request?: unknown; approved?: unknown };
    assert.equal(saved.text, 'Request approved. You can open the site now.');
    assert.equal(saved.type, 'success');
    assert.equal(saved.request, undefined);
    assert.equal(saved.approved, true);
  });

  void test('a reload shows the approved status without waiting or opening again', async () => {
    const session = new Map<string, string>();
    const first = installSubmitFixture({ session });
    main();
    first.elements.get('submit-unblock-request')?.click();
    await flushUntil(() => first.navigations.length > 0);

    clearBlockedPageGlobals();
    const reloaded = installSubmitFixture({ session });
    const back = recordHistoryBack();
    main();
    await flushTurns(10);

    assert.equal(
      reloaded.elements.get('request-status')?.textContent,
      'Request approved. You can open the site now.'
    );
    assert.deepEqual(reloaded.fetchUrls, []);
    assert.deepEqual(reloaded.navigations, []);

    reloaded.elements.get('go-back')?.click();
    assert.equal(back.count, 1);
    assert.deepEqual(reloaded.navigations, []);
  });

  void test('a page restored from memory shows the approved status and goes back to the previous page', async () => {
    const { elements, navigations, dispatchWindowEvent } = installSubmitFixture({
      originalUrl: 'https://blocked.example/lesson',
    });
    const back = recordHistoryBack();

    main();
    elements.get('submit-unblock-request')?.click();
    await flushUntil(() => navigations.length > 0);
    assert.deepEqual(navigations, ['https://blocked.example/lesson']);

    dispatchWindowEvent('pageshow', { persisted: true });
    await flushTurns(5);

    assert.equal(
      elements.get('request-status')?.textContent,
      'Request approved. You can open the site now.'
    );
    elements.get('go-back')?.click();
    assert.equal(back.count, 1);
    assert.deepEqual(navigations, ['https://blocked.example/lesson']);
  });

  void test('submits and opens again after another block', async () => {
    const { elements, navigations, runtimeMessages } = installSubmitFixture({
      originalUrl: 'https://blocked.example/lesson',
    });

    main();
    elements.get('submit-unblock-request')?.click();
    await flushUntil(() => navigations.length === 1);
    await flushUntil(() => elements.get('submit-unblock-request')?.disabled === false);

    assert.equal(
      elements.get('request-status')?.textContent,
      'Request approved. You can open the site now.'
    );
    const reasonInput = elements.get('request-reason');
    assert.ok(reasonInput);
    reasonInput.value = 'needed for class again';
    elements.get('submit-unblock-request')?.click();
    await flushUntil(() => navigations.length === 2);

    assert.equal(countActions(runtimeMessages, 'submitBlockedDomainRequest'), 2);
    assert.equal(
      elements.get('request-status')?.textContent,
      'Request approved. You can open the site now.'
    );
  });

  void test('keeps a second pending request when pageshow restores the page', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const session = new Map<string, string>();
      const { elements, navigations, dispatchWindowEvent } = installSubmitFixture({
        clock,
        session,
        statusResponses: [approvedStatus, pendingStatus],
      });
      clock.holdAt(clock.elapsed());
      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => navigations.length === 1);
      await flushUntil(() => elements.get('submit-unblock-request')?.disabled === false);

      const reasonInput = elements.get('request-reason');
      assert.ok(reasonInput);
      reasonInput.value = 'needed for class again';
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() =>
        (elements.get('request-status')?.textContent ?? '').includes('Waiting for approval')
      );
      await flushUntil(() => {
        const raw = session.get('openpath:blocked-request-status:blocked.example');
        if (!raw) return false;
        try {
          return (JSON.parse(raw) as { request?: { id?: string } }).request?.id === 'request-1';
        } catch {
          return false;
        }
      });

      dispatchWindowEvent('pageshow', { persisted: true });
      await flushTurns(5);

      assert.equal(
        elements.get('request-status')?.textContent,
        'Request sent. Waiting for approval...'
      );
      const saved = JSON.parse(
        session.get('openpath:blocked-request-status:blocked.example') ?? '{}'
      ) as { text?: unknown; type?: unknown; request?: { id?: string }; approved?: unknown };
      assert.equal(saved.text, 'Request sent. Waiting for approval...');
      assert.equal(saved.type, 'pending');
      assert.equal(saved.request?.id, 'request-1');
      assert.notEqual(saved.approved, true);
      clock.freeze();
    } finally {
      clock.restore();
    }
  });

  void test('goes back through history while a second request is pending', async () => {
    clearBlockedPageGlobals();
    const clock = installFakeClock();

    try {
      const session = new Map<string, string>();
      const { elements, navigations } = installSubmitFixture({
        clock,
        session,
        statusResponses: [approvedStatus, pendingStatus],
      });
      clock.holdAt(clock.elapsed());
      main();
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() => navigations.length === 1);
      await flushUntil(() => elements.get('submit-unblock-request')?.disabled === false);

      const reasonInput = elements.get('request-reason');
      assert.ok(reasonInput);
      reasonInput.value = 'needed for class again';
      elements.get('submit-unblock-request')?.click();
      await flushUntil(() =>
        (elements.get('request-status')?.textContent ?? '').includes('Waiting for approval')
      );

      const back = recordHistoryBack();
      elements.get('go-back')?.click();

      assert.equal(back.count, 1);
      assert.deepEqual(navigations, ['https://blocked.example/lesson']);
      clock.freeze();
    } finally {
      clock.restore();
    }
  });

  void test('does not let the background restore overwrite an approved status', async () => {
    clearBlockedPageGlobals();
    const session = new Map<string, string>();
    const first = installSubmitFixture({ session });
    main();
    first.elements.get('submit-unblock-request')?.click();
    await flushUntil(() => first.navigations.length > 0);

    clearBlockedPageGlobals();
    const reloaded = installSubmitFixture({
      session,
      error: 'OPENPATH_NATIVE_POLICY_BLOCKED',
      backgroundRequestStatus: {
        success: true,
        id: 'old-request',
        status: 'pending',
        domain: 'blocked.example',
      },
    });
    main();
    await flushTurns(10);

    assert.equal(
      reloaded.elements.get('request-status')?.textContent,
      'Request approved. You can open the site now.'
    );
    const saved = JSON.parse(
      session.get('openpath:blocked-request-status:blocked.example') ?? '{}'
    ) as { text?: unknown; approved?: unknown };
    assert.equal(saved.text, 'Request approved. You can open the site now.');
    assert.equal(saved.approved, true);
  });

  void test('opens the approved address from go back while the site is opening', async () => {
    const { elements, navigations } = installSubmitFixture({
      originalUrl: 'http://blocked.example/',
    });
    const back = recordHistoryBack();

    main();
    elements.get('submit-unblock-request')?.click();
    await flushUntil(() => navigations.length > 0);
    elements.get('go-back')?.click();

    assert.equal(back.count, 0);
    assert.deepEqual(navigations, ['http://blocked.example/', 'http://blocked.example/']);
  });
});
