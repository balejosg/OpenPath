import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  classifyMainFrameResponse,
  type MainFrameResponseKind,
} from '../src/lib/main-frame-response-kind.js';

function classify(
  headers: Record<string, string> | [string, string][],
  statusCode = 200
): MainFrameResponseKind {
  const entries = Array.isArray(headers) ? headers : Object.entries(headers);
  return classifyMainFrameResponse({
    statusCode,
    responseHeaders: entries.map(([name, value]) => ({ name, value })),
  });
}

void describe('main_frame response classification', () => {
  void test('followed redirects and bodiless statuses are never asked about', () => {
    for (const status of [301, 302, 303, 307, 308]) {
      assert.equal(classify({ Location: 'http://b.example/' }, status), 'ignore');
      assert.equal(classify({ location: 'http://b.example/' }, status), 'ignore');
    }
    for (const status of [204, 205, 304]) {
      assert.equal(classify({ 'Content-Type': 'text/html' }, status), 'ignore');
    }
  });

  void test('300 and 30x without a Location are classified by content', () => {
    assert.equal(
      classify({ Location: 'http://b.example/', 'Content-Type': 'text/html' }, 300),
      'page'
    );
    assert.equal(classify({ 'Content-Type': 'text/html' }, 302), 'page');
    assert.equal(classify({ Location: '  ', 'Content-Type': 'text/html' }, 301), 'page');
    assert.equal(classify({ 'Content-Type': 'application/pdf' }, 302), 'document');
  });

  void test('page-like content types', () => {
    for (const type of [
      'text/html',
      'TEXT/HTML; charset=UTF-8',
      'application/xhtml+xml',
      'text/xml',
      'application/xml',
      'image/svg+xml',
      'text/xsl',
      'application/rss+xml',
      'application/vnd.wap.xhtml+xml',
      'multipart/x-mixed-replace; boundary=frame',
      'unknown/unknown',
      'application/unknown',
      '*/*',
      'application/x-unknown-content-type',
    ]) {
      assert.equal(classify({ 'content-type': type }), 'page', type);
    }
  });

  void test('a missing, empty or unparseable content type is a page', () => {
    assert.equal(classify({}), 'page');
    assert.equal(classifyMainFrameResponse({ statusCode: 200 }), 'page');
    for (const type of ['', '   ', 'html', 'text/', '/html', 'text/ht ml', ';charset=utf-8']) {
      assert.equal(classify({ 'Content-Type': type }), 'page', JSON.stringify(type));
    }
    assert.equal(
      classifyMainFrameResponse({ statusCode: 200, responseHeaders: [{ name: 'Content-Type' }] }),
      'page'
    );
  });

  void test('everything else is a document', () => {
    for (const type of [
      'application/pdf',
      'image/png',
      'audio/mpeg',
      'video/mp4',
      'text/plain; charset=utf-8',
      'application/json',
      'application/octet-stream',
      'application/zip',
      'application/xml-dtd',
    ]) {
      assert.equal(classify({ 'Content-Type': type }), 'document', type);
    }
  });

  void test('attachment disposition wins over any content type', () => {
    for (const disposition of ['attachment', 'Attachment; filename="a.html"', ' ATTACHMENT ;x=1']) {
      assert.equal(
        classify({ 'Content-Type': 'text/html', 'Content-Disposition': disposition }),
        'document',
        disposition
      );
    }
    assert.equal(classify({ 'content-disposition': 'attachment' }), 'document');
    assert.equal(
      classify({ 'Content-Type': 'text/html', 'Content-Disposition': 'inline; filename="a"' }),
      'page'
    );
    assert.equal(
      classify({ 'Content-Type': 'text/html', 'Content-Disposition': 'attachmentx' }),
      'page'
    );
  });

  void test('any page-like value among several content types makes it a page', () => {
    assert.equal(classify({ 'Content-Type': 'application/pdf,text/html' }), 'page');
    assert.equal(classify({ 'Content-Type': 'text/html, application/pdf' }), 'page');
    assert.equal(classify({ 'Content-Type': 'application/pdf, image/png' }), 'document');
    assert.equal(classify({ 'Content-Type': 'application/pdf,' }), 'page');
    assert.equal(
      classify([
        ['Content-Type', 'application/pdf'],
        ['content-type', 'text/html'],
      ]),
      'page'
    );
    assert.equal(
      classify([
        ['Content-Type', 'application/pdf'],
        ['Content-Type', 'garbage'],
      ]),
      'page'
    );
  });

  void test('a comma inside a quoted parameter does not split the value', () => {
    assert.equal(
      classify({ 'Content-Type': 'application/pdf; name="Report, 2024.pdf"' }),
      'document'
    );
  });
});
