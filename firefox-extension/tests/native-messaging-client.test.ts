import assert from 'node:assert/strict';
import { describe, mock, test } from 'node:test';
import type { Browser } from 'webextension-polyfill';

import { createNativeMessagingClient } from '../src/lib/native-messaging-client.js';
import type { PersistentNativeTransport } from '../src/lib/persistent-native-transport.js';
import type { RuntimeDependencyProber } from '../src/lib/runtime-dependency-prober.js';
import type { NativeResponse } from '../src/lib/native-response.types.js';
import {
  LOCAL_RUNTIME_DEPENDENCY_BATCH_DELAY_MS,
  LOCAL_RUNTIME_DEPENDENCY_BATCH_MAX_ENTRIES,
  LOCAL_RUNTIME_DEPENDENCY_CACHE_MAX_ENTRIES,
  LOCAL_RUNTIME_DEPENDENCY_CACHE_STALE_TTL_MS,
  LOCAL_RUNTIME_DEPENDENCY_CACHE_TTL_MS,
  LOCAL_RUNTIME_DEPENDENCY_OVERLAY_VERSION,
  LOCAL_RUNTIME_DEPENDENCY_QUEUE_SOURCE,
  LOCAL_RUNTIME_DEPENDENCY_QUEUE_VERSION,
  LOCAL_RUNTIME_DEPENDENCY_QUEUED_DEDUPE_TTL_MS,
  NATIVE_HOST_CAPABILITIES,
  NATIVE_TRANSPORT_CHECK_TIMEOUT_MS,
  NATIVE_TRANSPORT_CHEAP_READ_TIMEOUT_MS,
  NATIVE_TRANSPORT_ENQUEUE_TIMEOUT_MS,
  RUNTIME_DEPENDENCY_ACTIONS,
  createRuntimeDependencyCacheKey,
  createRuntimeDependencyPendingKey,
  isPendingRuntimeDependencyResponse,
  isQueuedRuntimeDependencyResponse,
  isReadyRuntimeDependencyResponse,
  resolveRuntimeDependencyReadiness,
} from '../src/lib/runtime-dependency-protocol.js';

async function flushMicrotasks(): Promise<void> {
  for (let i = 0; i < 10; i += 1) {
    await Promise.resolve();
  }
}

function createBrowserStub(sendResult: unknown): Browser {
  return {
    runtime: {
      connectNative: () =>
        ({
          onDisconnect: {
            addListener: () => undefined,
          },
        }) as never,
      lastError: undefined,
      sendNativeMessage: () => Promise.resolve(sendResult as never),
    },
  } as unknown as Browser;
}

function createRecordingBrowserStub(handler: (message: unknown) => unknown): {
  browser: Browser;
  messages: unknown[];
} {
  const messages: unknown[] = [];
  return {
    browser: {
      runtime: {
        connectNative: () =>
          ({
            onDisconnect: {
              addListener: () => undefined,
            },
          }) as never,
        lastError: undefined,
        sendNativeMessage: (_hostName: string, message: unknown) => {
          messages.push(message);
          return Promise.resolve(handler(message) as never);
        },
      },
    } as unknown as Browser,
    messages,
  };
}

await describe('native messaging client', async () => {
  await test('exports local runtime dependency protocol constants and cache semantics', () => {
    assert.deepEqual(RUNTIME_DEPENDENCY_ACTIONS, {
      allowLocal: 'allow-local-runtime-dependency',
      allowLocalBatch: 'allow-local-runtime-dependency-batch',
      checkLocal: 'check-local-runtime-dependency',
      reportExtensionDiagnostics: 'report-extension-diagnostics',
      recordBrowserActivity: 'record-browser-activity',
      getSignedPolicy: 'get-signed-policy',
      getNavigationPolicy: 'get-navigation-policy',
      getLocalHosts: 'get-local-hosts',
    });
    assert.equal(LOCAL_RUNTIME_DEPENDENCY_BATCH_DELAY_MS, 25);
    assert.equal(LOCAL_RUNTIME_DEPENDENCY_BATCH_MAX_ENTRIES, 20);
    assert.equal(LOCAL_RUNTIME_DEPENDENCY_CACHE_TTL_MS, 60 * 1000);
    assert.equal(LOCAL_RUNTIME_DEPENDENCY_CACHE_STALE_TTL_MS, 30 * 60 * 1000);
    assert.equal(LOCAL_RUNTIME_DEPENDENCY_QUEUED_DEDUPE_TTL_MS, 5 * 1000);
    assert.equal(LOCAL_RUNTIME_DEPENDENCY_CACHE_MAX_ENTRIES, 100);
    assert.equal(LOCAL_RUNTIME_DEPENDENCY_QUEUE_VERSION, 1);
    assert.equal(LOCAL_RUNTIME_DEPENDENCY_OVERLAY_VERSION, 1);
    assert.equal(LOCAL_RUNTIME_DEPENDENCY_QUEUE_SOURCE, 'firefox-webrequest-local');
    assert.equal(
      createRuntimeDependencyCacheKey({
        anchorHost: 'Allowed.EXAMPLE',
        dependencyHost: 'CDN.EXAMPLE',
      }),
      'allowed.example|cdn.example'
    );
    assert.equal(
      createRuntimeDependencyPendingKey({
        anchorHost: 'Allowed.EXAMPLE',
        dependencyHost: 'CDN.EXAMPLE',
        requestType: 'Script',
      }),
      'allowed.example|cdn.example|script'
    );
    assert.equal(isQueuedRuntimeDependencyResponse({ success: true, queued: true }), true);
    assert.equal(
      isQueuedRuntimeDependencyResponse({ success: true, runtimeDependencyState: 'queued' }),
      true
    );
    assert.equal(
      isReadyRuntimeDependencyResponse({ success: true, runtimeDependencyState: 'ready' }),
      true
    );
    assert.equal(isReadyRuntimeDependencyResponse({ success: true }), false);
    assert.equal(isPendingRuntimeDependencyResponse({ success: true }), true);
    assert.equal(isPendingRuntimeDependencyResponse({ success: true, queued: true }), true);
    assert.equal(
      isPendingRuntimeDependencyResponse({ success: true, runtimeDependencyState: 'pending' }),
      true
    );
    assert.equal(isPendingRuntimeDependencyResponse({ success: false, error: 'denied' }), false);
    assert.equal(
      resolveRuntimeDependencyReadiness({ runtimeDependencyState: 'denied' }),
      'terminal'
    );
    assert.equal(
      resolveRuntimeDependencyReadiness({ runtimeDependencyState: 'error' }),
      'terminal'
    );
    assert.equal(resolveRuntimeDependencyReadiness(undefined), 'terminal');
  });

  await test('maps native check responses to popup-friendly fields', async () => {
    const client = createNativeMessagingClient({
      browserApi: createBrowserStub({
        success: true,
        results: [
          {
            domain: 'example.com',
            in_whitelist: true,
            policy_active: true,
            policy_decision: 'allowed',
            policy_reason: 'whitelist-domain',
            policy_version: 'v1',
            portal_recovery_eligible: true,
            resolves: true,
            resolved_ip: '127.0.0.1',
          },
        ],
      }),
      hostName: 'whitelist_native_host',
    });

    assert.deepEqual(await client.checkDomains(['example.com']), {
      success: true,
      results: [
        {
          domain: 'example.com',
          inWhitelist: true,
          policyActive: true,
          policyDecision: 'allowed',
          policyReason: 'whitelist-domain',
          policyVersion: 'v1',
          portalRecoveryEligible: true,
          resolves: true,
          resolvedIp: '127.0.0.1',
        },
      ],
    });
  });

  await test('reports host availability from ping responses', async () => {
    const client = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
    });

    assert.equal(await client.isAvailable(), true);
  });

  await test('requests captive portal recovery without browser-generated requestId', async () => {
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      action: 'recover-captive-portal-navigation',
      triggerHost: 'portal.example',
      tabId: 42,
      requestId: 'native-request-1',
      portalModeActive: true,
    }));
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
    });

    const response = await client.recoverCaptivePortalNavigation({
      triggerHost: 'portal.example',
      tabId: 42,
    });

    assert.equal(response.success, true);
    assert.equal(response.requestId, 'native-request-1');
    assert.deepEqual(messages, [
      {
        action: 'recover-captive-portal-navigation',
        operation: 'open',
        triggerHost: 'portal.example',
        tabId: 42,
      },
    ]);
    assert.equal('requestId' in (messages[0] as Record<string, unknown>), false);
  });

  await test('passes captive portal recovery hosts in the native recovery payload', async () => {
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      action: 'recover-captive-portal-navigation',
      triggerHost: 'login.wedu.example',
      tabId: 43,
      requestId: 'native-request-2',
      portalModeActive: true,
    }));
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
    });

    const response = await client.recoverCaptivePortalNavigation({
      triggerHost: 'login.wedu.example',
      portalRecoveryHosts: ['login.wedu.example', 'assets.wedu.example'],
      tabId: 43,
    });

    assert.equal(response.success, true);
    assert.deepEqual(messages, [
      {
        action: 'recover-captive-portal-navigation',
        operation: 'open',
        triggerHost: 'login.wedu.example',
        portalRecoveryHosts: ['login.wedu.example', 'assets.wedu.example'],
        tabId: 43,
      },
    ]);
    assert.equal('requestId' in (messages[0] as Record<string, unknown>), false);
  });

  await test('batches simultaneous local runtime dependency requests', async () => {
    const { browser, messages } = createRecordingBrowserStub((message) => {
      assert.deepEqual(message, {
        action: 'allow-local-runtime-dependency-batch',
        entries: [
          {
            anchorHost: 'www.reddit.com',
            dependencyHost: 'www.redditstatic.com',
            requestType: 'script',
          },
          {
            anchorHost: 'www.reddit.com',
            dependencyHost: 'emoji.redditmedia.com',
            requestType: 'image',
          },
        ],
      });
      return {
        success: true,
        action: 'allow-local-runtime-dependency-batch',
        results: [
          {
            success: true,
            action: 'allow-local-runtime-dependency',
            anchorHost: 'www.reddit.com',
            dependencyHost: 'www.redditstatic.com',
            requestType: 'script',
          },
          {
            success: true,
            action: 'allow-local-runtime-dependency',
            anchorHost: 'www.reddit.com',
            dependencyHost: 'emoji.redditmedia.com',
            requestType: 'image',
          },
        ],
      };
    });
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
    });

    const [scriptResult, imageResult] = await Promise.all([
      client.allowLocalRuntimeDependency({
        anchorHost: 'www.reddit.com',
        dependencyHost: 'www.redditstatic.com',
        requestType: 'script',
      }),
      client.allowLocalRuntimeDependency({
        anchorHost: 'www.reddit.com',
        dependencyHost: 'emoji.redditmedia.com',
        requestType: 'image',
      }),
    ]);

    assert.equal(messages.length, 1);
    assert.equal(scriptResult.success, true);
    assert.equal(imageResult.success, true);
  });

  await test('uses confirmed local runtime dependency cache without IPC', async () => {
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      action: 'allow-local-runtime-dependency-batch',
      results: [
        {
          success: true,
          action: 'allow-local-runtime-dependency',
          anchorHost: 'allowed.example',
          dependencyHost: 'cdn.example',
          requestType: 'script',
          runtimeDependencyState: 'ready',
        },
      ],
    }));
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
    });

    assert.equal(
      (
        await client.allowLocalRuntimeDependency({
          anchorHost: 'allowed.example',
          dependencyHost: 'cdn.example',
          requestType: 'script',
        })
      ).success,
      true
    );
    assert.deepEqual(
      await client.allowLocalRuntimeDependency({
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'xmlhttprequest',
      }),
      {
        success: true,
        action: 'allow-local-runtime-dependency',
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        runtimeDependencyState: 'ready',
        cached: true,
      }
    );
    assert.equal(messages.length, 1);
  });

  await test('bounds confirmed local runtime dependency cache entries', async () => {
    const { browser, messages } = createRecordingBrowserStub((message) => {
      const entries =
        typeof message === 'object' && message !== null && 'entries' in message
          ? (message as { entries?: unknown }).entries
          : undefined;
      assert.ok(Array.isArray(entries));
      return {
        success: true,
        action: 'allow-local-runtime-dependency-batch',
        results: entries.map((entry) => ({
          ...(entry as object),
          success: true,
          action: 'allow-local-runtime-dependency',
          runtimeDependencyState: 'ready',
        })),
      };
    });
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
      runtimeDependencyCacheMaxEntries: 2,
    });

    for (const dependencyHost of ['cdn-1.example', 'cdn-2.example', 'cdn-3.example']) {
      assert.equal(
        (
          await client.allowLocalRuntimeDependency({
            anchorHost: 'allowed.example',
            dependencyHost,
            requestType: 'script',
          })
        ).success,
        true
      );
    }

    assert.equal(
      (
        await client.allowLocalRuntimeDependency({
          anchorHost: 'allowed.example',
          dependencyHost: 'cdn-1.example',
          requestType: 'image',
        })
      ).success,
      true
    );
    assert.equal(messages.length, 4);
  });

  await test('falls back to single local runtime dependency action when batch is unknown', async () => {
    const { browser, messages } = createRecordingBrowserStub((message) => {
      const action =
        typeof message === 'object' && message !== null && 'action' in message
          ? (message as { action?: unknown }).action
          : undefined;
      if (action === 'allow-local-runtime-dependency-batch') {
        return {
          success: false,
          error: 'Unknown action: allow-local-runtime-dependency-batch',
        };
      }
      return {
        success: true,
        action: 'allow-local-runtime-dependency',
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'script',
      };
    });
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
    });

    const result = await client.allowLocalRuntimeDependency({
      anchorHost: 'allowed.example',
      dependencyHost: 'cdn.example',
      requestType: 'script',
    });

    assert.equal(result.success, true);
    assert.deepEqual(messages, [
      {
        action: 'allow-local-runtime-dependency-batch',
        entries: [
          {
            anchorHost: 'allowed.example',
            dependencyHost: 'cdn.example',
            requestType: 'script',
          },
        ],
      },
      {
        action: 'allow-local-runtime-dependency',
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'script',
      },
    ]);
  });

  await test('does not cache failed local runtime dependency responses', async () => {
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      action: 'allow-local-runtime-dependency-batch',
      results: [
        {
          success: false,
          action: 'allow-local-runtime-dependency',
          anchorHost: 'allowed.example',
          dependencyHost: 'cdn.example',
          requestType: 'script',
          error: 'OpenPath update task did not write expected domains',
        },
      ],
    }));
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
    });

    assert.equal(
      (
        await client.allowLocalRuntimeDependency({
          anchorHost: 'allowed.example',
          dependencyHost: 'cdn.example',
          requestType: 'script',
        })
      ).success,
      false
    );
    assert.equal(
      (
        await client.allowLocalRuntimeDependency({
          anchorHost: 'allowed.example',
          dependencyHost: 'cdn.example',
          requestType: 'script',
        })
      ).success,
      false
    );
    assert.equal(messages.length, 2);
  });

  await test('dedupes queued local runtime dependency responses only briefly', async () => {
    const originalNow = Date.now;
    let now = 1_000_000;
    Date.now = (): number => now;

    try {
      const { browser, messages } = createRecordingBrowserStub(() => ({
        success: true,
        action: 'allow-local-runtime-dependency-batch',
        results: [
          {
            success: true,
            action: 'allow-local-runtime-dependency',
            anchorHost: 'allowed.example',
            dependencyHost: 'cdn.example',
            requestType: 'script',
            queued: true,
          },
        ],
      }));
      const client = createNativeMessagingClient({
        browserApi: browser,
        hostName: 'whitelist_native_host',
      });

      assert.equal(
        (
          await client.allowLocalRuntimeDependency({
            anchorHost: 'allowed.example',
            dependencyHost: 'cdn.example',
            requestType: 'script',
          })
        ).queued,
        true
      );
      assert.deepEqual(
        await client.allowLocalRuntimeDependency({
          anchorHost: 'allowed.example',
          dependencyHost: 'cdn.example',
          requestType: 'script',
        }),
        {
          success: true,
          action: 'allow-local-runtime-dependency',
          anchorHost: 'allowed.example',
          dependencyHost: 'cdn.example',
          requestType: 'script',
          queued: true,
          deduped: true,
        }
      );
      assert.equal(messages.length, 1);

      now += 6_000;
      assert.equal(
        (
          await client.allowLocalRuntimeDependency({
            anchorHost: 'allowed.example',
            dependencyHost: 'cdn.example',
            requestType: 'script',
          })
        ).queued,
        true
      );
      assert.equal(messages.length, 2);
    } finally {
      Date.now = originalNow;
    }
  });

  await test('bounds queued local runtime dependency dedupe entries', async () => {
    const { browser, messages } = createRecordingBrowserStub((message) => {
      const entries =
        typeof message === 'object' && message !== null && 'entries' in message
          ? (message as { entries?: unknown }).entries
          : undefined;
      assert.ok(Array.isArray(entries));
      return {
        success: true,
        action: 'allow-local-runtime-dependency-batch',
        results: entries.map((entry) => ({
          ...(entry as object),
          success: true,
          action: 'allow-local-runtime-dependency',
          queued: true,
        })),
      };
    });
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
      runtimeDependencyCacheMaxEntries: 2,
    });

    for (const dependencyHost of ['queued-1.example', 'queued-2.example', 'queued-3.example']) {
      assert.equal(
        (
          await client.allowLocalRuntimeDependency({
            anchorHost: 'allowed.example',
            dependencyHost,
            requestType: 'script',
          })
        ).queued,
        true
      );
    }

    assert.equal(
      (
        await client.allowLocalRuntimeDependency({
          anchorHost: 'allowed.example',
          dependencyHost: 'queued-1.example',
          requestType: 'script',
        })
      ).queued,
      true
    );
    assert.equal(messages.length, 4);
  });

  await test('shares one in-flight native operation per dependency', async () => {
    let releaseNative!: () => void;
    const nativeGate = new Promise<void>((resolve) => {
      releaseNative = resolve;
    });
    let markFirstRequestSent!: () => void;
    const firstRequestSent = new Promise<void>((resolve) => {
      markFirstRequestSent = resolve;
    });
    const { browser, messages } = createRecordingBrowserStub(() => {
      markFirstRequestSent();
      return nativeGate.then(() => ({
        success: true,
        action: 'allow-local-runtime-dependency-batch',
        results: [
          {
            success: true,
            action: 'allow-local-runtime-dependency',
            anchorHost: 'allowed.example',
            dependencyHost: 'cdn.example',
            requestType: 'script',
            runtimeDependencyState: 'ready',
          },
        ],
      }));
    });
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
    });

    const firstRequest = client.allowLocalRuntimeDependency({
      anchorHost: 'allowed.example',
      dependencyHost: 'cdn.example',
      requestType: 'script',
    });
    await firstRequestSent;

    const secondRequest = client.allowLocalRuntimeDependency({
      anchorHost: 'allowed.example',
      dependencyHost: 'cdn.example',
      requestType: 'script',
    });
    releaseNative();

    const [firstResponse, secondResponse] = await Promise.all([firstRequest, secondRequest]);
    assert.equal(messages.length, 1);
    assert.equal(firstResponse.success, true);
    assert.equal(secondResponse.success, true);
    assert.equal(secondResponse.runtimeDependencyState, 'ready');
  });

  await test('keeps legacy acknowledgements out of the confirmed-ready cache', async () => {
    const originalNow = Date.now;
    let now = 2_000_000;
    Date.now = (): number => now;

    try {
      const { browser, messages } = createRecordingBrowserStub(() => ({
        success: true,
        action: 'allow-local-runtime-dependency-batch',
        results: [
          {
            success: true,
            action: 'allow-local-runtime-dependency',
            anchorHost: 'allowed.example',
            dependencyHost: 'cdn.example',
            requestType: 'script',
          },
        ],
      }));
      const client = createNativeMessagingClient({
        browserApi: browser,
        hostName: 'whitelist_native_host',
      });

      const firstResponse = await client.allowLocalRuntimeDependency({
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'script',
      });
      assert.equal(firstResponse.success, true);
      assert.equal(firstResponse.cached, undefined);

      const deduped = await client.allowLocalRuntimeDependency({
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'script',
      });
      assert.equal(deduped.deduped, true);
      assert.equal(deduped.cached, undefined);
      assert.equal(messages.length, 1);

      now += LOCAL_RUNTIME_DEPENDENCY_QUEUED_DEDUPE_TTL_MS + 1;
      await client.allowLocalRuntimeDependency({
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'script',
      });
      assert.equal(messages.length, 2);
    } finally {
      Date.now = originalNow;
    }
  });

  await test('confirms stale ready cache entries before treating them as ready again', async () => {
    const originalNow = Date.now;
    let now = 3_000_000;
    Date.now = (): number => now;

    try {
      const { browser, messages } = createRecordingBrowserStub((message) => {
        const action =
          typeof message === 'object' && message !== null && 'action' in message
            ? (message as { action?: unknown }).action
            : undefined;
        if (action === 'check-local-runtime-dependency') {
          return {
            success: true,
            action: 'check-local-runtime-dependency',
            ready: true,
            runtimeDependencyState: 'ready',
          };
        }
        return {
          success: true,
          action: 'allow-local-runtime-dependency-batch',
          results: [
            {
              success: true,
              action: 'allow-local-runtime-dependency',
              anchorHost: 'allowed.example',
              dependencyHost: 'cdn.example',
              requestType: 'script',
              runtimeDependencyState: 'ready',
            },
          ],
        };
      });
      const client = createNativeMessagingClient({
        browserApi: browser,
        hostName: 'whitelist_native_host',
      });

      await client.allowLocalRuntimeDependency({
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'script',
      });
      assert.equal(messages.length, 1);

      now += LOCAL_RUNTIME_DEPENDENCY_CACHE_TTL_MS + 1;
      const confirmedResponse = await client.allowLocalRuntimeDependency({
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'xmlhttprequest',
      });
      assert.equal(confirmedResponse.runtimeDependencyState, 'ready');
      assert.equal(confirmedResponse.confirmed, true);
      assert.equal(messages.length, 2);
      assert.deepEqual(messages[1], {
        action: 'check-local-runtime-dependency',
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
      });

      const freshResponse = await client.allowLocalRuntimeDependency({
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'script',
      });
      assert.equal(freshResponse.cached, true);
      assert.equal(messages.length, 2);
    } finally {
      Date.now = originalNow;
    }
  });

  await test('re-runs the allow flow when readiness confirmation fails', async () => {
    const originalNow = Date.now;
    let now = 4_000_000;
    Date.now = (): number => now;

    try {
      const { browser, messages } = createRecordingBrowserStub((message) => {
        const action =
          typeof message === 'object' && message !== null && 'action' in message
            ? (message as { action?: unknown }).action
            : undefined;
        if (action === 'check-local-runtime-dependency') {
          return {
            success: true,
            action: 'check-local-runtime-dependency',
            ready: false,
          };
        }
        return {
          success: true,
          action: 'allow-local-runtime-dependency-batch',
          results: [
            {
              success: true,
              action: 'allow-local-runtime-dependency',
              anchorHost: 'allowed.example',
              dependencyHost: 'cdn.example',
              requestType: 'script',
              runtimeDependencyState: 'ready',
            },
          ],
        };
      });
      const client = createNativeMessagingClient({
        browserApi: browser,
        hostName: 'whitelist_native_host',
      });

      await client.allowLocalRuntimeDependency({
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'script',
      });
      assert.equal(messages.length, 1);

      now += LOCAL_RUNTIME_DEPENDENCY_CACHE_TTL_MS + 1;
      const response = await client.allowLocalRuntimeDependency({
        anchorHost: 'allowed.example',
        dependencyHost: 'cdn.example',
        requestType: 'script',
      });
      assert.equal(response.runtimeDependencyState, 'ready');
      assert.equal(response.confirmed, undefined);
      assert.deepEqual(
        messages.map((message) => (message as { action?: unknown }).action),
        [
          'allow-local-runtime-dependency-batch',
          'check-local-runtime-dependency',
          'allow-local-runtime-dependency-batch',
        ]
      );
    } finally {
      Date.now = originalNow;
    }
  });

  await test('warmUp calls connectNative once and resolves without throwing', async () => {
    let connectNativeCalls = 0;
    const browser: Browser = {
      runtime: {
        connectNative: () => {
          connectNativeCalls++;
          return {
            onDisconnect: {
              addListener: () => undefined,
            },
          } as never;
        },
        lastError: undefined,
        sendNativeMessage: () => Promise.resolve(undefined as never),
      },
    } as unknown as Browser;
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
    });

    await assert.doesNotReject(async () => {
      await client.warmUp();
    });
    assert.equal(connectNativeCalls, 1);
  });

  await test('warmUp resolves without throwing even when connectNative throws', async () => {
    const browser: Browser = {
      runtime: {
        connectNative: (): never => {
          throw new Error('native host not found');
        },
        lastError: undefined,
        sendNativeMessage: () => Promise.resolve(undefined as never),
      },
    } as unknown as Browser;
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
    });

    await assert.doesNotReject(async () => {
      await client.warmUp();
    });
  });

  await test('warmUp does not open a second connection when already connected', async () => {
    let connectNativeCalls = 0;
    const browser: Browser = {
      runtime: {
        connectNative: () => {
          connectNativeCalls++;
          return {
            onDisconnect: {
              addListener: () => undefined,
            },
          } as never;
        },
        lastError: undefined,
        sendNativeMessage: () => Promise.resolve(undefined as never),
      },
    } as unknown as Browser;
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
    });

    await client.warmUp();
    await client.warmUp();
    assert.equal(connectNativeCalls, 1);
  });
});

await describe('native messaging client persistent transport', async () => {
  const input = {
    anchorHost: 'www.reddit.com',
    dependencyHost: 'www.redditstatic.com',
    requestType: 'script',
  };

  function waitForMs(ms: number): Promise<void> {
    return new Promise((resolve) => {
      setTimeout(resolve, ms);
    });
  }

  function createFakeTransportStub(
    options: {
      ready?: boolean;
      connecting?: boolean;
      capabilities?: string[];
      callImpl?: (message: Record<string, unknown>) => Promise<unknown>;
      settleConnecting?: boolean;
    } = {}
  ): {
    transport: PersistentNativeTransport;
    calls: Record<string, unknown>[];
    callOptions: { timeoutMs?: number }[];
    markedUnhealthy: string[];
  } {
    const ready = options.ready ?? true;
    const capabilitySet = new Set(
      options.capabilities ?? [
        NATIVE_HOST_CAPABILITIES.enqueue,
        NATIVE_HOST_CAPABILITIES.checkBatch,
        NATIVE_HOST_CAPABILITIES.idEcho,
        NATIVE_HOST_CAPABILITIES.autoReload,
      ]
    );
    const calls: Record<string, unknown>[] = [];
    const callOptions: { timeoutMs?: number }[] = [];
    const markedUnhealthy: string[] = [];
    let connecting = options.connecting ?? false;
    const transport: PersistentNativeTransport = {
      ensureConnected: () => Promise.resolve(ready),
      waitUntilReady: () => {
        if (connecting && options.settleConnecting) {
          connecting = false;
        }
        return Promise.resolve(ready);
      },
      isConnecting: () => connecting,
      isReady: () => ready,
      supports: (capability) => ready && capabilitySet.has(capability),
      getProtocolVersion: () => 2,
      onReady: () => () => undefined,
      getCapabilities: () => capabilitySet,
      getLastDisconnectError: () => null,
      getState: () =>
        ready ? ('ready' as const) : connecting ? ('connecting' as const) : ('idle' as const),
      call: (message, callOption) => {
        calls.push(message);
        callOptions.push(callOption ?? {});
        return options.callImpl ? options.callImpl(message) : Promise.resolve({ success: true });
      },
      markUnhealthy: (reason) => {
        markedUnhealthy.push(reason);
      },
      shutdown: () => undefined,
    };
    return { transport, calls, callOptions, markedUnhealthy };
  }

  function createFakeProberStub(): {
    prober: RuntimeDependencyProber;
    settle: (target: typeof input, response: NativeResponse) => boolean;
    count: () => number;
  } {
    const entries = new Map<string, { onSettled: (response: NativeResponse) => void }>();
    const keyOf = (target: typeof input): string => `${target.anchorHost}|${target.dependencyHost}`;
    const prober: RuntimeDependencyProber = {
      register: (regInput, onSettled) => {
        entries.set(keyOf(regInput), { onSettled });
      },
      has: (regInput) => entries.has(keyOf(regInput)),
      size: () => entries.size,
      stop: () => undefined,
    };
    return {
      prober,
      settle: (target: typeof input, response: NativeResponse): boolean => {
        const entry = entries.get(keyOf(target));
        if (!entry) return false;
        entries.delete(keyOf(target));
        entry.onSettled(response);
        return true;
      },
      count: () => entries.size,
    };
  }

  await test('enqueues over the port and releases the request when the prober observes ready', async () => {
    const { transport, calls } = createFakeTransportStub({
      callImpl: (message) => {
        if (message.action === 'allow-local-runtime-dependency-batch') {
          return Promise.resolve({
            success: true,
            results: [{ success: true, runtimeDependencyState: 'pending', ...input }],
          });
        }
        return Promise.resolve({ success: true });
      },
    });
    const fakeProber = createFakeProberStub();
    const client = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: transport,
      runtimeDependencyProber: fakeProber.prober,
    });
    const applied: unknown[] = [];
    client.onRuntimeDependencyApplied((appliedInput) => {
      applied.push(appliedInput);
    });

    const pendingPromise = client.allowLocalRuntimeDependency(input);
    await waitForMs(60);

    assert.equal(calls.length, 1);
    const batchCall = calls[0];
    assert.ok(batchCall, 'expected one persistent batch call');
    assert.equal(batchCall.action, 'allow-local-runtime-dependency-batch');
    assert.equal(batchCall.mode, 'enqueue');
    assert.equal(fakeProber.count(), 1);

    let settled = false;
    void pendingPromise.then(() => {
      settled = true;
    });
    await waitForMs(20);
    assert.equal(settled, false, 'a pending entry must keep the request open');

    assert.equal(
      fakeProber.settle(input, { success: true, runtimeDependencyState: 'ready' }),
      true
    );
    const response = await pendingPromise;
    assert.equal(response.runtimeDependencyState, 'ready');
    assert.deepEqual(applied, [input]);
  });

  await test('keeps a slow port call pending instead of falling back while the port is live', async () => {
    const { transport, calls, markedUnhealthy } = createFakeTransportStub({
      callImpl: () => Promise.reject(new Error('slow host')),
    });
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      results: [{ success: true, runtimeDependencyState: 'queued', ...input }],
    }));
    const fakeProber = createFakeProberStub();
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
      persistentTransport: transport,
      runtimeDependencyProber: fakeProber.prober,
    });

    const pendingPromise = client.allowLocalRuntimeDependency(input);
    await waitForMs(60);

    // Phase 2D D1: a slow enqueue must not spawn one-shot hosts while the port
    // is still reported as live; the entries stay pending on the prober.
    assert.equal(calls.length, 1);
    assert.equal(messages.length, 0);
    assert.equal(fakeProber.count(), 1);
    assert.deepEqual(markedUnhealthy, []);

    let settled = false;
    void pendingPromise.then(() => {
      settled = true;
    });
    await waitForMs(20);
    assert.equal(settled, false);
  });

  await test('falls back to the one-shot path after the port is gone', async () => {
    const { transport } = createFakeTransportStub({ ready: false });
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      results: [{ success: true, runtimeDependencyState: 'queued', ...input }],
    }));
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
      persistentTransport: transport,
    });

    const response = await client.allowLocalRuntimeDependency(input);

    assert.equal(response.success, true);
    assert.equal(messages.length, 1);
  });

  await test('never falls back to the one-shot path while the capability probe is in flight', async () => {
    const { transport, calls } = createFakeTransportStub({ ready: false, connecting: true });
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      results: [{ success: true, ...input }],
    }));
    const fakeProber = createFakeProberStub();
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
      persistentTransport: transport,
      runtimeDependencyProber: fakeProber.prober,
    });

    const pendingPromise = client.allowLocalRuntimeDependency(input);
    await waitForMs(60);

    // Still connecting: keep the entry pending on the prober, never legacy.
    assert.equal(messages.length, 0);
    assert.equal(calls.length, 0);
    assert.equal(fakeProber.count(), 1);
    assert.equal(
      fakeProber.settle(input, { success: true, runtimeDependencyState: 'ready' }),
      true
    );
    const response = await pendingPromise;
    assert.equal(response.runtimeDependencyState, 'ready');
  });

  await test('settles an in-flight probe before deciding on the legacy path', async () => {
    const { transport, calls } = createFakeTransportStub({
      ready: false,
      connecting: true,
      settleConnecting: true,
      callImpl: () =>
        Promise.resolve({
          success: true,
          results: [{ success: true, runtimeDependencyState: 'ready', ...input }],
        }),
    });
    // The stub reports ready:false, so the client must not treat the port as
    // ready even after the probe settles; it takes the documented legacy path.
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      results: [{ success: true, runtimeDependencyState: 'ready', ...input }],
    }));
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
      persistentTransport: transport,
    });

    const response = await client.allowLocalRuntimeDependency(input);
    assert.equal(response.success, true);
    assert.equal(messages.length, 1);
    assert.equal(calls.length, 0);
  });

  await test('uses per-action port timeouts for enqueue, checks and cheap reads', async () => {
    mock.timers.enable({ apis: ['setTimeout'] });
    try {
      const { transport, calls, callOptions } = createFakeTransportStub({
        callImpl: (message) => {
          if (message.action === 'allow-local-runtime-dependency-batch') {
            return Promise.resolve({
              success: true,
              results: [{ success: true, runtimeDependencyState: 'pending', ...input }],
            });
          }
          if (message.action === 'check-local-runtime-dependency') {
            return Promise.resolve({
              success: true,
              results: [{ success: true, runtimeDependencyState: 'ready', ...input }],
            });
          }
          return Promise.resolve({ success: true });
        },
      });
      const client = createNativeMessagingClient({
        browserApi: createBrowserStub({ success: true }),
        hostName: 'whitelist_native_host',
        persistentTransport: transport,
      });

      const pendingResult = client.allowLocalRuntimeDependency(input);
      mock.timers.tick(LOCAL_RUNTIME_DEPENDENCY_BATCH_DELAY_MS);
      await flushMicrotasks();
      mock.timers.tick(150);
      await flushMicrotasks();
      const settledResponse = await pendingResult;
      assert.equal(settledResponse.runtimeDependencyState, 'ready');

      await client.sendCheapRead({ action: 'get-policy-version' });

      const enqueueIndex = calls.findIndex(
        (message) => message.action === 'allow-local-runtime-dependency-batch'
      );
      const checkIndex = calls.findIndex(
        (message) => message.action === 'check-local-runtime-dependency'
      );
      const readIndex = calls.findIndex((message) => message.action === 'get-policy-version');
      assert.ok(enqueueIndex >= 0 && checkIndex >= 0 && readIndex >= 0);
      assert.equal(callOptions[enqueueIndex]?.timeoutMs, NATIVE_TRANSPORT_ENQUEUE_TIMEOUT_MS);
      assert.equal(callOptions[checkIndex]?.timeoutMs, NATIVE_TRANSPORT_CHECK_TIMEOUT_MS);
      assert.equal(callOptions[readIndex]?.timeoutMs, NATIVE_TRANSPORT_CHEAP_READ_TIMEOUT_MS);
      assert.equal(NATIVE_TRANSPORT_ENQUEUE_TIMEOUT_MS, 10_000);
      assert.equal(NATIVE_TRANSPORT_CHECK_TIMEOUT_MS, 5_000);
      assert.equal(NATIVE_TRANSPORT_CHEAP_READ_TIMEOUT_MS, 5_000);
    } finally {
      mock.timers.reset();
    }
  });

  await test('keeps the legacy flow when the host does not announce enqueue', async () => {
    const { transport, calls } = createFakeTransportStub({
      capabilities: [NATIVE_HOST_CAPABILITIES.checkBatch, NATIVE_HOST_CAPABILITIES.idEcho],
    });
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      results: [{ success: true, ...input }],
    }));
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
      persistentTransport: transport,
    });

    assert.equal(client.isPersistentTransportReady(), false);
    const response = await client.allowLocalRuntimeDependency(input);

    assert.equal(response.success, true);
    assert.equal(calls.length, 0);
    assert.equal(messages.length, 1);
    assert.equal(
      (messages[0] as { action?: string }).action,
      'allow-local-runtime-dependency-batch'
    );
  });

  await test('reports the transport as pending while the capability probe is in flight', () => {
    const connecting = createFakeTransportStub({ ready: false, connecting: true });
    const connectingClient = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: connecting.transport,
    });
    assert.equal(connectingClient.isPersistentTransportPending(), true);

    const ready = createFakeTransportStub();
    const readyClient = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: ready.transport,
    });
    assert.equal(readyClient.isPersistentTransportPending(), true);

    const idle = createFakeTransportStub({ ready: false });
    const idleClient = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: idle.transport,
    });
    assert.equal(idleClient.isPersistentTransportPending(), false);
  });

  await test('gates the auto-reload capability on the full enqueue protocol', () => {
    const partial = createFakeTransportStub({
      capabilities: [NATIVE_HOST_CAPABILITIES.enqueue, NATIVE_HOST_CAPABILITIES.idEcho],
    });
    const partialClient = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: partial.transport,
    });
    assert.equal(partialClient.isPersistentTransportReady(), true);
    assert.equal(partialClient.isAutoReloadCapable(), false);

    const full = createFakeTransportStub();
    const fullClient = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: full.transport,
    });
    assert.equal(fullClient.isAutoReloadCapable(), true);
  });

  await test('sends cheap periodic reads over the port and falls back to one-shot hosts', async () => {
    const { transport, calls } = createFakeTransportStub();
    const client = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: transport,
    });
    await client.sendCheapRead({ action: 'get-policy-version' });
    assert.equal(calls.length, 1);
    assert.equal(calls[0]?.action, 'get-policy-version');

    const notReady = createFakeTransportStub({ ready: false });
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      version: 'v1',
    }));
    const legacyClient = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
      persistentTransport: notReady.transport,
    });
    const response = (await legacyClient.sendCheapRead({ action: 'get-policy-version' })) as {
      version?: string;
    };
    assert.equal(response.version, 'v1');
    assert.equal(messages.length, 1);
    assert.equal(notReady.calls.length, 0);
  });

  await test('reads the policy version over the port only, never through a one-shot host', async () => {
    const answers: unknown[] = [
      { success: true, version: 'v1' },
      { success: false, error: 'policy-unavailable' },
      { success: true, version: '' },
    ];
    const port = createFakeTransportStub({
      callImpl: () => {
        const answer = answers.shift();
        return answer ? Promise.resolve(answer) : Promise.reject(new Error('port closed'));
      },
    });
    const { browser, messages } = createRecordingBrowserStub(() => ({
      success: true,
      version: 'spawned',
    }));
    const client = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
      persistentTransport: port.transport,
    });

    assert.equal(await client.readPolicyVersionOverPort(), 'v1');
    assert.equal(await client.readPolicyVersionOverPort(), null);
    assert.equal(await client.readPolicyVersionOverPort(), null);
    assert.equal(await client.readPolicyVersionOverPort(), null);
    assert.deepEqual(
      port.calls.map((call) => call.action),
      Array.from({ length: 4 }, () => 'get-policy-version')
    );
    assert.equal(port.callOptions[0]?.timeoutMs, NATIVE_TRANSPORT_CHEAP_READ_TIMEOUT_MS);

    const notReady = createFakeTransportStub({ ready: false });
    const portless = createNativeMessagingClient({
      browserApi: browser,
      hostName: 'whitelist_native_host',
      persistentTransport: notReady.transport,
    });
    assert.equal(await portless.readPolicyVersionOverPort(), null);
    assert.equal(notReady.calls.length, 0);
    assert.equal(messages.length, 0);
  });

  await test('a second request for the same pending dependency resolves with the same ready state', async () => {
    const { transport } = createFakeTransportStub({
      callImpl: (message) => {
        if (message.action === 'allow-local-runtime-dependency-batch') {
          return Promise.resolve({
            success: true,
            results: [{ success: true, runtimeDependencyState: 'pending', ...input }],
          });
        }
        return Promise.resolve({ success: true });
      },
    });
    const fakeProber = createFakeProberStub();
    const client = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: transport,
      runtimeDependencyProber: fakeProber.prober,
    });

    const first = client.allowLocalRuntimeDependency(input);
    await waitForMs(60);
    const second = client.allowLocalRuntimeDependency(input);
    await waitForMs(20);

    assert.equal(fakeProber.count(), 1, 'the prober must keep a single pending entry');
    fakeProber.settle(input, { success: true, runtimeDependencyState: 'ready' });

    const [firstResponse, secondResponse] = await Promise.all([first, second]);
    assert.equal(firstResponse.runtimeDependencyState, 'ready');
    assert.equal(secondResponse.runtimeDependencyState, 'ready');
  });

  await test('getNavigationPolicy is not available until the port is ready and capable', async () => {
    const stubs = [
      createFakeTransportStub({
        ready: false,
        capabilities: [NATIVE_HOST_CAPABILITIES.navigationPolicy],
      }),
      createFakeTransportStub({
        ready: false,
        connecting: true,
        capabilities: [NATIVE_HOST_CAPABILITIES.navigationPolicy],
      }),
      createFakeTransportStub({ capabilities: [NATIVE_HOST_CAPABILITIES.idEcho] }),
    ];
    for (const { transport, calls } of stubs) {
      const { browser, messages } = createRecordingBrowserStub(() => ({ success: true }));
      const client = createNativeMessagingClient({
        browserApi: browser,
        hostName: 'whitelist_native_host',
        persistentTransport: transport,
      });

      assert.equal(await client.getNavigationPolicy(['dep.example']), null);
      assert.equal(calls.length, 0);
      assert.equal(messages.length, 0, 'sendNativeMessage must never be used');
    }
  });

  function createNavigationPolicyClient(
    callImpl: (message: Record<string, unknown>) => Promise<unknown>,
    ready = true
  ): ReturnType<typeof createFakeTransportStub> & {
    client: ReturnType<typeof createNativeMessagingClient>;
    logged: unknown[][];
  } {
    const logged: unknown[][] = [];
    const stub = createFakeTransportStub({
      ready,
      capabilities: [NATIVE_HOST_CAPABILITIES.navigationPolicy],
      callImpl,
    });
    const client = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: stub.transport,
      logger: {
        info: (...args: unknown[]): void => {
          logged.push(args);
        },
        error: (...args: unknown[]): void => {
          logged.push(args);
        },
      },
    });
    return { ...stub, client, logged };
  }

  await test('getNavigationPolicy reads embedded_only strictly and defaults missing hosts', async () => {
    const { client, calls, callOptions } = createNavigationPolicyClient(() =>
      Promise.resolve({
        success: true,
        results: [
          { domain: 'dep.example', embedded_only: true, policy_version: 'v7' },
          { domain: 'open.example', embedded_only: 'true', policy_version: 'v7' },
          { domain: 'upper.example', embedded_only: true, policy_version: 'v7' },
        ],
      })
    );
    const hosts = ['dep.example', 'open.example', 'Upper.Example.', 'absent.example'];

    const result = await client.getNavigationPolicy(hosts);

    assert.deepEqual(calls, [{ action: 'get-navigation-policy', domains: hosts }]);
    // Longer than the 4 s hold, so a slow answer can still block late.
    assert.deepEqual(callOptions, [{ timeoutMs: 10_000 }]);
    assert.deepEqual(
      [...(result ?? [])],
      [
        ['dep.example', { embeddedOnly: true, policyVersion: 'v7' }],
        ['open.example', { embeddedOnly: false, policyVersion: 'v7' }],
        ['Upper.Example.', { embeddedOnly: true, policyVersion: 'v7' }],
        ['absent.example', { embeddedOnly: false, policyVersion: '' }],
      ]
    );
  });

  await test('getNavigationPolicy splits hosts into batches of 50', async () => {
    const { client, calls } = createNavigationPolicyClient((message) =>
      Promise.resolve({
        success: true,
        results: (message.domains as string[]).map((domain) => ({
          domain,
          embedded_only: true,
          policy_version: 'v1',
        })),
      })
    );
    const hosts = Array.from({ length: 120 }, (_value, index) => `dep-${index.toString()}.example`);

    const result = await client.getNavigationPolicy(hosts);

    assert.deepEqual(
      calls.map((call) => (call.domains as string[]).length),
      [50, 50, 20]
    );
    assert.equal(result?.size, 120);
    assert.equal(result.get('dep-119.example')?.embeddedOnly, true);
  });

  await test('getNavigationPolicy with no hosts sends nothing and still tells availability', async () => {
    const available = createNavigationPolicyClient(() => Promise.resolve({ success: true }));
    const unavailable = createNavigationPolicyClient(
      () => Promise.resolve({ success: true }),
      false
    );

    assert.deepEqual([...((await available.client.getNavigationPolicy([])) ?? [null])], []);
    assert.equal(await unavailable.client.getNavigationPolicy([]), null);
    assert.equal(available.calls.length, 0);
  });

  await test('getNavigationPolicy rejects when the host answers with a failure', async () => {
    const { client, logged } = createNavigationPolicyClient(() =>
      Promise.resolve({ success: false, error: 'Unknown action' })
    );
    const hosts = Array.from({ length: 60 }, (_value, index) => `dep-${index.toString()}.example`);

    // Unlike "not available" (null), this is worth asking again.
    await assert.rejects(client.getNavigationPolicy(hosts), /Unknown action/);
    assert.deepEqual(logged, [
      ['[Monitor] Navigation policy query unsuccessful', { hosts, error: 'Unknown action' }],
    ]);
  });

  await test('getNavigationPolicy rejects when the port call fails', async () => {
    const { client, logged } = createNavigationPolicyClient(() =>
      Promise.reject(new Error('timed out'))
    );

    await assert.rejects(client.getNavigationPolicy(['dep.example']), /timed out/);
    assert.deepEqual(logged, [
      ['[Monitor] Navigation policy query failed', { hosts: ['dep.example'], error: 'timed out' }],
    ]);
  });

  await test('getNavigationPolicy logs nothing when it is merely not available', async () => {
    const { client, logged } = createNavigationPolicyClient(
      () => Promise.resolve({ success: true }),
      false
    );

    assert.equal(await client.getNavigationPolicy(['dep.example']), null);
    assert.deepEqual(logged, []);
  });

  await test('getNavigationPolicy and sendCheapRead kick reconnect when transport is in backoff', async () => {
    let ensureCalls = 0;
    const backoffTransport: PersistentNativeTransport = {
      ensureConnected: () => {
        ensureCalls += 1;
        return Promise.resolve(false);
      },
      waitUntilReady: () => Promise.resolve(false),
      isConnecting: () => false,
      isReady: () => false,
      supports: () => false,
      getProtocolVersion: () => 2,
      onReady: () => () => undefined,
      getCapabilities: () => new Set(),
      getLastDisconnectError: () => null,
      getState: () => 'backoff',
      call: () => Promise.reject(new Error('not ready')),
      markUnhealthy: () => undefined,
      shutdown: () => undefined,
    };
    const client = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true, version: 'v1' }),
      hostName: 'whitelist_native_host',
      persistentTransport: backoffTransport,
    });

    assert.equal(await client.getNavigationPolicy(['dep.example']), null);
    assert.equal(ensureCalls, 1);
    assert.deepEqual(await client.sendCheapRead({ action: 'get-policy-version' }), {
      success: true,
      version: 'v1',
    });
    assert.equal(ensureCalls, 2);
  });

  await test('getLocalHosts returns self hosts when capable, null when unsupported or failing, and kicks reconnect on backoff', async () => {
    const capableStub = createFakeTransportStub({
      capabilities: [NATIVE_HOST_CAPABILITIES.localHosts],
      callImpl: () =>
        Promise.resolve({
          success: true,
          action: 'get-local-hosts',
          ips: ['172.23.1.50', 42],
          hostnames: ['aula-pc09', 'aula-pc09.local', null],
        }),
    });
    const capable = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: capableStub.transport,
    });
    assert.deepEqual(await capable.getLocalHosts(), {
      ips: ['172.23.1.50'],
      hostnames: ['aula-pc09', 'aula-pc09.local'],
    });

    const unsupportedStub = createFakeTransportStub({
      capabilities: [NATIVE_HOST_CAPABILITIES.navigationPolicy],
      callImpl: () => Promise.resolve({ success: true, ips: ['1.2.3.4'], hostnames: ['x'] }),
    });
    const unsupported = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: unsupportedStub.transport,
    });
    assert.equal(await unsupported.getLocalHosts(), null);

    const failingStub = createFakeTransportStub({
      capabilities: [NATIVE_HOST_CAPABILITIES.localHosts],
      callImpl: () => Promise.resolve({ success: false, error: 'boom' }),
    });
    const failing = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: failingStub.transport,
    });
    assert.equal(await failing.getLocalHosts(), null);

    let ensureCalls = 0;
    const backoffTransport: PersistentNativeTransport = {
      ensureConnected: () => {
        ensureCalls += 1;
        return Promise.resolve(false);
      },
      waitUntilReady: () => Promise.resolve(false),
      isConnecting: () => false,
      isReady: () => false,
      supports: () => false,
      getProtocolVersion: () => 2,
      onReady: () => () => undefined,
      getCapabilities: () => new Set(),
      getLastDisconnectError: () => null,
      getState: () => 'backoff',
      call: () => Promise.reject(new Error('not ready')),
      markUnhealthy: () => undefined,
      shutdown: () => undefined,
    };
    const backoffClient = createNativeMessagingClient({
      browserApi: createBrowserStub({ success: true }),
      hostName: 'whitelist_native_host',
      persistentTransport: backoffTransport,
    });
    assert.equal(await backoffClient.getLocalHosts(), null);
    assert.equal(ensureCalls, 1);
  });
});
