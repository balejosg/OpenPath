import assert from 'node:assert/strict';
import { test } from 'node:test';

import {
  buildPathRulePatterns,
  extractHostname,
  isExtensionUrl,
  unwrapViewerUrl,
} from '../src/lib/path-blocking.js';

void test('path-blocking utilities normalize extension URLs and path patterns', () => {
  assert.equal(isExtensionUrl('moz-extension://abc/page.html'), true);
  assert.equal(isExtensionUrl('https://example.test'), false);
  assert.equal(extractHostname('https://example.test/path'), 'example.test');
  assert.deepEqual(buildPathRulePatterns('youtube'), ['*://*youtube*']);
});

void test('a view-source URL is read as the page it shows', () => {
  assert.equal(
    unwrapViewerUrl('view-source:https://a.example/x?y=1#z'),
    'https://a.example/x?y=1#z'
  );
  assert.equal(unwrapViewerUrl('VIEW-Source:http://a.example/'), 'http://a.example/');
  assert.equal(
    unwrapViewerUrl('https://a.example/view-source:x'),
    'https://a.example/view-source:x'
  );
  assert.equal(unwrapViewerUrl('about:blank'), 'about:blank');
  assert.equal(extractHostname('view-source:https://a.example/x'), 'a.example');
  assert.equal(extractHostname('view-source:'), null);
});

void test('a Reader View URL is read as the article it shows', () => {
  const article = 'https://a.example/x?y=1&z=2#part';
  const reader = `about:reader?url=${encodeURIComponent(article)}`;

  assert.equal(unwrapViewerUrl(reader), article);
  assert.equal(unwrapViewerUrl(`view-source:${reader}`), article);
  assert.equal(unwrapViewerUrl(`view-source:view-source:${reader}`), article);
  assert.equal(unwrapViewerUrl(`ABOUT:Reader?x=1&url=${encodeURIComponent(article)}`), article);
  assert.equal(extractHostname(reader), 'a.example');
});

void test('a Reader View target spelled another way is read as the URL it names', () => {
  for (const [spelling, article] of [
    [' https://a.example/x', 'https://a.example/x'],
    ['\thttps://a.example/x', 'https://a.example/x'],
    ['https:/a.example/x', 'https://a.example/x'],
    ['https:a.example/x', 'https://a.example/x'],
    ['https:\\\\a.example\\x', 'https://a.example/x'],
    ['HTTPS://A.example/x', 'https://a.example/x'],
    ['Http:a.example', 'http://a.example/'],
  ] as const) {
    const reader = `about:reader?url=${encodeURIComponent(spelling)}`;
    assert.equal(unwrapViewerUrl(reader), article, JSON.stringify(spelling));
    assert.equal(unwrapViewerUrl(`view-source:${reader}`), article, JSON.stringify(spelling));
  }
});

void test('a Reader View URL without a web target stays as it is', () => {
  for (const url of [
    'about:reader',
    'about:reader?',
    'about:reader?url=',
    'about:reader?other=https%3A%2F%2Fa.example%2F',
    'about:reader?url=%E0%A4%A',
    'about:reader?url=a.example%2Fx',
    'about:reader?url=https%3A%2F%2F',
    `about:reader?url=${encodeURIComponent('file:///home/a.html')}`,
    `about:reader?url=${encodeURIComponent('about:config')}`,
    `about:reader?url=${encodeURIComponent(' javascript:alert(1)')}`,
    `about:reader?url=${encodeURIComponent('data:text/html,x')}`,
    `about:reader?url=${encodeURIComponent('moz-extension://unit-test/a.html')}`,
    `about:reader?url=${encodeURIComponent('view-source:https://a.example/')}`,
    'https://a.example/about:reader?url=https%3A%2F%2Fb.example%2F',
  ]) {
    assert.equal(unwrapViewerUrl(url), url, url);
    assert.equal(unwrapViewerUrl(`view-source:${url}`), url, url);
  }
});
