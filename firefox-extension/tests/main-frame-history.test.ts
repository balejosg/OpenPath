import assert from 'node:assert';
import { describe, test } from 'node:test';

import { createMainFrameHistory, type MainFrameHistory } from '../src/lib/main-frame-history.js';

const HTTP = 'http://blocked.example/page#part';
const HTTPS = 'https://blocked.example/page#part';
const UNKNOWN_HOST = 'Error code 2152398878';
const BINDING_ABORTED = 'Error code 2152398850';

function upgradedLoad(options?: { errorPageTimeoutMs: number }): MainFrameHistory {
  const history = createMainFrameHistory(options);
  history.noteRequest({ tabId: 5, requestId: '1', url: HTTP });
  history.noteRedirect({
    tabId: 5,
    requestId: '1',
    url: HTTP,
    redirectUrl: HTTPS,
    statusCode: 0,
  });
  history.noteRequest({ tabId: 5, requestId: '1', url: HTTPS });
  return history;
}

void describe('main frame history', () => {
  void test('answers the http address of an upgraded load, with its fragment', () => {
    assert.equal(upgradedLoad().requestedUrl(5, HTTPS), HTTP);
  });

  void test('waits for the error page of a failed load before answering', async () => {
    const history = upgradedLoad();

    history.noteError({ tabId: 5, url: HTTPS, error: UNKNOWN_HOST });
    const answer = history.settleFailedLoad(5, 'Blocked.Example');
    history.noteCommitted({ tabId: 5, url: HTTPS });

    assert.equal(await answer, true);
    assert.equal(await history.settleFailedLoad(5, 'blocked.example'), true);
    assert.equal(await history.settleFailedLoad(5, 'other.example'), false);
    assert.equal(await history.settleFailedLoad(6, 'blocked.example'), false);
  });

  void test('answers no once something else takes the place of the error page', async () => {
    const superseded = [
      (history: MainFrameHistory): void => {
        history.noteCommitted({ tabId: 5, url: 'https://other.example/' });
      },
      (history: MainFrameHistory): void => {
        history.noteRequest({ tabId: 5, requestId: '2', url: HTTPS });
      },
      (history: MainFrameHistory): void => {
        history.disposeTab(5);
      },
    ];

    for (const supersede of superseded) {
      const history = upgradedLoad();
      history.noteError({ tabId: 5, url: HTTPS, error: UNKNOWN_HOST });
      const answer = history.settleFailedLoad(5, 'blocked.example');
      supersede(history);
      assert.equal(await answer, false);
    }
  });

  void test('gives up on an error page that is never committed', async () => {
    const history = upgradedLoad({ errorPageTimeoutMs: 5 });

    history.noteError({ tabId: 5, url: HTTPS, error: UNKNOWN_HOST });

    assert.equal(await history.settleFailedLoad(5, 'blocked.example'), false);
  });

  void test('does not wait for an aborted load, which gets no error page', async () => {
    const history = upgradedLoad();

    history.noteError({ tabId: 5, url: HTTPS, error: BINDING_ABORTED });
    history.noteCommitted({ tabId: 5, url: HTTPS });

    assert.equal(await history.settleFailedLoad(5, 'blocked.example'), false);
  });

  void test('ignores failures of another address and forgets a closed tab', async () => {
    const history = upgradedLoad();

    history.noteError({ tabId: 5, url: HTTP, error: UNKNOWN_HOST });
    history.noteCommitted({ tabId: 5, url: HTTPS });
    assert.equal(await history.settleFailedLoad(5, 'blocked.example'), false);

    history.disposeTab(5);
    assert.equal(history.requestedUrl(5, HTTPS), HTTPS);
  });
});
