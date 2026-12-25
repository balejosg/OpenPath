import { after, before, describe, test } from 'node:test';
import assert from 'node:assert';
import http from 'node:http';

import { startStudentFixtureServer, type StartedStudentFixtureServer } from './fixture-server.js';

interface HttpResult {
  statusCode: number;
  headers: http.IncomingHttpHeaders;
  body: string;
}

function requestFixture(params: {
  server: StartedStudentFixtureServer;
  host: string;
  path: string;
  method?: string;
  body?: string;
  headers?: http.OutgoingHttpHeaders;
}): Promise<HttpResult> {
  return new Promise((resolve, reject) => {
    const request = http.request(
      {
        host: params.server.host,
        port: params.server.port,
        path: params.path,
        method: params.method ?? 'GET',
        headers: {
          ...params.headers,
          Host: `${params.host}:${String(params.server.port)}`,
        },
      },
      (response) => {
        const chunks: Buffer[] = [];
        response.on('data', (chunk: Buffer) => {
          chunks.push(chunk);
        });
        response.on('end', () => {
          resolve({
            statusCode: response.statusCode ?? 0,
            headers: response.headers,
            body: Buffer.concat(chunks).toString('utf8'),
          });
        });
      }
    );

    request.on('error', reject);
    request.end(params.body);
  });
}

let fixtureServer: StartedStudentFixtureServer;

await describe('student fixture server', async () => {
  before(async () => {
    fixtureServer = await startStudentFixtureServer();
  });

  after(async () => {
    await fixtureServer.close();
  });

  await test('serves the portal page with subdomain probe markers', async () => {
    const response = await requestFixture({
      server: fixtureServer,
      host: fixtureServer.fixtures.portal,
      path: '/ok',
    });

    assert.strictEqual(response.statusCode, 200);
    assert.match(response.headers['content-type'] ?? '', /text\/html/);
    assert.match(response.body, /id="page-status">ok</);
    assert.match(response.body, /id="subdomain-status">pending</);
    assert.match(response.body, /runSubdomainProbe/);
    assert.match(response.body, /cdn\.portal\.127\.0\.0\.1\.sslip\.io/);
  });

  await test('serves the portal subdomain probe against the configured fixture suffix', async () => {
    const previousSuffix = process.env.OPENPATH_STUDENT_HOST_SUFFIX;
    let configuredServer: StartedStudentFixtureServer | undefined;
    process.env.OPENPATH_STUDENT_HOST_SUFFIX = '192-168-56-103.sslip.io';

    try {
      configuredServer = await startStudentFixtureServer();
      const response = await requestFixture({
        server: configuredServer,
        host: configuredServer.fixtures.portal,
        path: '/ok',
      });

      assert.strictEqual(response.statusCode, 200);
      assert.match(response.body, /cdn\.portal\.192-168-56-103\.sslip\.io/);
      assert.doesNotMatch(response.body, /cdn\.portal\.127\.0\.0\.1\.sslip\.io/);
    } finally {
      await configuredServer?.close();
      if (previousSuffix === undefined) {
        delete process.env.OPENPATH_STUDENT_HOST_SUFFIX;
      } else {
        process.env.OPENPATH_STUDENT_HOST_SUFFIX = previousSuffix;
      }
    }
  });

  await test('serves the CDN asset endpoint for subdomain probes', async () => {
    const response = await requestFixture({
      server: fixtureServer,
      host: fixtureServer.fixtures.cdnPortal,
      path: '/asset.js',
    });

    assert.strictEqual(response.statusCode, 200);
    assert.match(response.headers['content-type'] ?? '', /application\/javascript/);
    assert.match(response.body, /__openpathPortalAssetLoaded/);
  });

  await test('serves the site page with iframe, xhr, and fetch probes', async () => {
    const response = await requestFixture({
      server: fixtureServer,
      host: fixtureServer.fixtures.site,
      path: '/ok',
    });

    assert.strictEqual(response.statusCode, 200);
    assert.match(response.body, /id="page-status">ok</);
    assert.match(response.body, /id="subdomain-status">pending</);
    assert.match(response.body, /id="iframe-status">pending</);
    assert.match(response.body, /id="xhr-status">pending</);
    assert.match(response.body, /id="fetch-status">pending</);
    assert.match(response.body, /runSubdomainProbe/);
    assert.match(response.body, /runIframeProbe/);
    assert.match(response.body, /runXhrProbe/);
    assert.match(response.body, /runFetchProbe/);
  });

  await test('serves private site routes and JSON probes', async () => {
    const privateResponse = await requestFixture({
      server: fixtureServer,
      host: fixtureServer.fixtures.site,
      path: '/private',
    });
    assert.strictEqual(privateResponse.statusCode, 200);
    assert.match(privateResponse.body, /Private Fixture/);

    const iframeResponse = await requestFixture({
      server: fixtureServer,
      host: fixtureServer.fixtures.site,
      path: '/iframe/private',
    });
    assert.strictEqual(iframeResponse.statusCode, 200);
    assert.match(iframeResponse.body, /Iframe Fixture/);

    const xhrResponse = await requestFixture({
      server: fixtureServer,
      host: fixtureServer.fixtures.site,
      path: '/xhr/private.json',
    });
    assert.strictEqual(xhrResponse.statusCode, 200);
    assert.match(xhrResponse.headers['content-type'] ?? '', /application\/json/);
    assert.deepStrictEqual(JSON.parse(xhrResponse.body), { status: 'ok', kind: 'xhr-private' });

    const fetchResponse = await requestFixture({
      server: fixtureServer,
      host: fixtureServer.fixtures.site,
      path: '/fetch/private.json',
    });
    assert.strictEqual(fetchResponse.statusCode, 200);
    assert.deepStrictEqual(JSON.parse(fetchResponse.body), { status: 'ok', kind: 'fetch-private' });
  });

  await test('serves host-routed image, stylesheet, and font probes', async () => {
    const suffix = fixtureServer.fixtures.site.replace(/^site\./, '');

    const imageResponse = await requestFixture({
      server: fixtureServer,
      host: `image.ajax-dependency.${suffix}`,
      path: '/pixel.png',
    });
    assert.strictEqual(imageResponse.statusCode, 200);
    assert.match(imageResponse.headers['content-type'] ?? '', /image\/png/);

    const stylesheetResponse = await requestFixture({
      server: fixtureServer,
      host: `style.ajax-dependency.${suffix}`,
      path: '/style.css',
    });
    assert.strictEqual(stylesheetResponse.statusCode, 200);
    assert.match(stylesheetResponse.headers['content-type'] ?? '', /text\/css/);
    assert.match(stylesheetResponse.body, /--openpath-style-probe/);

    const fontResponse = await requestFixture({
      server: fixtureServer,
      host: `font.ajax-dependency.${suffix}`,
      path: '/font.woff2',
    });
    assert.strictEqual(fontResponse.statusCode, 200);
    assert.match(fontResponse.headers['content-type'] ?? '', /font\/woff2/);
  });

  await test('exposes DNS discovery spike URLs with approved site origin and typed dependencies', () => {
    const urls = fixtureServer.urls.dnsDiscoverySpike;

    assert.strictEqual(new URL(urls.origin).hostname, fixtureServer.fixtures.site);

    const expectedHosts = {
      fetch: 'api.dns-discovery-fetch.127.0.0.1.sslip.io',
      xhr: 'api.dns-discovery-xhr.127.0.0.1.sslip.io',
      script: 'cdn.dns-discovery-script.127.0.0.1.sslip.io',
      image: 'image.dns-discovery-image.127.0.0.1.sslip.io',
      css: 'style.dns-discovery-css.127.0.0.1.sslip.io',
      font: 'font.dns-discovery-font.127.0.0.1.sslip.io',
    };

    for (const [type, host] of Object.entries(expectedHosts)) {
      assert.strictEqual(new URL(urls[type as keyof typeof expectedHosts]).hostname, host);
      assert.notStrictEqual(host, fixtureServer.fixtures.site);
      assert.notStrictEqual(host, fixtureServer.fixtures.apiSite);
    }
  });

  await test('returns host-specific 404s for unknown routes or hosts', async () => {
    const unknownRoute = await requestFixture({
      server: fixtureServer,
      host: fixtureServer.fixtures.portal,
      path: '/missing',
    });
    assert.strictEqual(unknownRoute.statusCode, 404);

    const unknownHost = await requestFixture({
      server: fixtureServer,
      host: 'unknown.invalid.test',
      path: '/ok',
    });
    assert.strictEqual(unknownHost.statusCode, 404);
  });

  await test('serves real allowed HTTP error responses for browser policy scenarios', async () => {
    for (const status of [403, 404, 500] as const) {
      const response = await requestFixture({
        server: fixtureServer,
        host: fixtureServer.fixtures.site,
        path: `/status/${status}`,
      });
      assert.strictEqual(response.statusCode, status);
      assert.match(response.body, new RegExp(`id="http-status">${status}<`));
    }
  });

  await test('serves the navigation-guard page on any host with its beacon id', async () => {
    const response = await requestFixture({
      server: fixtureServer,
      host: 'random.dep-made-up.example',
      path: '/eo/page?id=abc',
    });

    assert.strictEqual(response.statusCode, 200);
    assert.match(response.headers['content-type'] ?? '', /text\/html/);
    assert.strictEqual(response.headers['cache-control'], 'no-store');
    assert.match(response.body, /id="eo-page"/);
    assert.match(response.body, /\/eo\/beacon\?id=abc/);
  });

  await test('logs every navigation-guard request by id, beacons included', async () => {
    const host = 'dep-log.example';
    await requestFixture({ server: fixtureServer, host, path: '/eo/page?id=log1' });
    await requestFixture({ server: fixtureServer, host, path: '/eo/beacon?id=log1' });
    const response = await requestFixture({
      server: fixtureServer,
      host: '127.0.0.1',
      path: '/eo/__log?id=log1',
    });
    const entries = JSON.parse(response.body) as { path: string; host: string; status: number }[];

    assert.deepStrictEqual(
      entries.map((entry) => [entry.path, entry.host, entry.status]),
      [
        ['/eo/page', host, 200],
        ['/eo/beacon', host, 204],
      ]
    );
  });

  await test('announces the response types the navigation guard tells apart', async () => {
    const expectations: [string, RegExp][] = [
      ['/eo/document.pdf', /^application\/pdf/],
      ['/eo/image.png', /^image\/png/],
      ['/eo/text.txt', /^text\/plain/],
      ['/eo/data.json', /^application\/json/],
      ['/eo/image.svg', /^image\/svg\+xml/],
      ['/eo/feed.rss', /^application\/rss\+xml/],
      ['/eo/sheet.xsl', /^text\/xsl/],
    ];
    for (const [path, contentType] of expectations) {
      const response = await requestFixture({ server: fixtureServer, host: 'dep.example', path });
      assert.strictEqual(response.statusCode, 200, path);
      assert.match(response.headers['content-type'] ?? '', contentType, path);
    }

    const attachment = await requestFixture({
      server: fixtureServer,
      host: 'dep.example',
      path: '/eo/attachment?id=dl1',
    });
    assert.match(attachment.headers['content-type'] ?? '', /^text\/html/);
    assert.strictEqual(
      attachment.headers['content-disposition'],
      'attachment; filename="eo-dl1.html"'
    );
  });

  await test('answers redirects, 300, POST and revalidation for the navigation guard', async () => {
    const host = 'dep.example';
    const redirect = await requestFixture({
      server: fixtureServer,
      host,
      path: `/eo/redirect?to=${encodeURIComponent('http://allowed.example/ok')}`,
    });
    assert.strictEqual(redirect.statusCode, 302);
    assert.strictEqual(redirect.headers.location, 'http://allowed.example/ok');

    const multiple = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/multiple?id=m1',
    });
    assert.strictEqual(multiple.statusCode, 300);
    assert.match(multiple.body, /\/eo\/beacon\?id=m1/);

    const post = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/post?id=p1',
      method: 'POST',
      body: 'field=value',
    });
    assert.strictEqual(post.statusCode, 200);
    const noContent = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/post-204?id=p2',
      method: 'POST',
      body: 'field=other',
    });
    assert.strictEqual(noContent.statusCode, 204);
    const postLog = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/__log?id=p2',
    });
    assert.strictEqual((JSON.parse(postLog.body) as { body: string }[])[0]?.body, 'field=other');

    for (const path of ['/eo/revalidate-page?id=r1', '/eo/revalidate.pdf?id=r2']) {
      const first = await requestFixture({ server: fixtureServer, host, path });
      assert.strictEqual(first.statusCode, 200, path);
      assert.strictEqual(first.headers['cache-control'], 'no-cache', path);
      const again = await requestFixture({
        server: fixtureServer,
        host,
        path,
        headers: { 'If-None-Match': String(first.headers.etag) },
      });
      assert.strictEqual(again.statusCode, 304, path);
    }

    const cached = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/cached-page?id=c1',
    });
    assert.strictEqual(cached.headers['cache-control'], 'max-age=3600');
  });

  await test('serves a service worker that answers one navigation by itself', async () => {
    const host = 'dep.example';
    const register = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/sw-register?id=s1',
    });
    assert.match(register.body, /serviceWorker\.register\('\/eo\/sw\.js\?id=s1'/);
    const worker = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/sw.js?id=s1',
    });
    assert.match(worker.headers['content-type'] ?? '', /javascript/);
    assert.match(worker.body, /\/eo\/sw-target/);
    assert.match(worker.body, /\/eo\/beacon\?id=s1/);
  });

  await test('serves the pages the reader, content-type and unload cases need', async () => {
    const host = 'dep.example';
    const unknownType = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/unknown-type?id=u1',
    });
    assert.strictEqual(unknownType.headers['content-type'], 'application/x-unknown-content-type');
    assert.match(unknownType.body, /\/eo\/beacon\?id=u1/);

    const article = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/article?id=a1',
    });
    assert.match(article.headers['content-type'] ?? '', /^text\/html/);
    assert.match(article.body, /<article><h1>eo article title<\/h1>/);
    assert.ok(article.body.length > 4000, 'too short for the reader to extract');

    const unload = await requestFixture({ server: fixtureServer, host, path: '/eo/unload?id=b1' });
    assert.match(unload.body, /addEventListener\('beforeunload'/);
    assert.match(unload.body, /\/eo\/beacon\?id=b1/);
  });

  await test('serves one URL as text that the service worker later answers as HTML', async () => {
    const host = 'dep.example';
    const fromNetwork = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/sw-later?id=s2',
    });
    assert.match(fromNetwork.headers['content-type'] ?? '', /^text\/plain/);
    const worker = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/sw.js?id=s2',
    });
    assert.match(worker.body, /\/eo\/sw-later/);
    // A worker left by another case must not answer this one's URLs.
    assert.match(worker.body, /searchParams\.get\('id'\) === "s2"/);
    const register = await requestFixture({
      server: fixtureServer,
      host,
      path: '/eo/sw-register?id=s2',
    });
    // The worker stays registered for the rest of the lane: only its own paths.
    assert.match(register.body, /scope: '\/eo\/sw-'/);
  });

  await test('holds back only the chosen request of an id, so that a load can be stopped', async () => {
    const get = async (): Promise<number> => {
      const startedAt = Date.now();
      const response = await requestFixture({
        server: fixtureServer,
        host: 'dep.example',
        path: '/eo/image.png?id=stall1&stallAt=2&stallMs=400',
      });
      assert.strictEqual(response.headers['content-type'], 'image/png');
      return Date.now() - startedAt;
    };
    assert.ok((await get()) < 300, 'the first request was held');
    assert.ok((await get()) >= 380, 'the second request was not held');
    assert.ok((await get()) < 300, 'the third request was held');
  });

  await test('lets a response be kept when asked to, so that "back" can show it again', async () => {
    const response = await requestFixture({
      server: fixtureServer,
      host: 'dep.example',
      path: '/eo/text.txt?id=kept1&cache=1',
    });
    assert.strictEqual(response.headers['cache-control'], 'max-age=3600');
  });

  await test('records the guard timing reported by the probe extension', async () => {
    await requestFixture({
      server: fixtureServer,
      host: '127.0.0.1',
      path: '/eo/timing?id=perf&kind=page&ms=12',
    });
    const response = await requestFixture({
      server: fixtureServer,
      host: '127.0.0.1',
      path: '/eo/__log?id=perf',
    });
    const [entry] = JSON.parse(response.body) as { query: Record<string, string> }[];
    assert.strictEqual(entry?.query.ms, '12');
    assert.strictEqual(entry.query.kind, 'page');
  });
});
