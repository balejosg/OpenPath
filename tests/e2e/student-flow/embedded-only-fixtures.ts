/**
 * Responses for the embedded-only navigation guard scenarios. Everything lives
 * under `/eo/` and answers on any host, so a learned host (or a made-up
 * subdomain of it) can serve them.
 *
 * A page that renders reports it with `/eo/beacon?id=`; `/eo/__log?id=` returns
 * every request seen for an id. `stallAt=n&stallMs=ms` holds back the answer to
 * the n-th request of an id, as a slow server would; `cache=1` lets the
 * response be kept.
 */
import type { IncomingMessage, ServerResponse } from 'node:http';

export interface EmbeddedOnlyRequestEntry {
  path: string;
  method: string;
  host: string;
  status: number;
  at: number;
  query: Record<string, string>;
  ifNoneMatch?: string;
  body: string;
}

const ETAG = '"eo-v1"';
const MAX_ENTRIES_PER_ID = 500;
const PIXEL = Buffer.from(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
  'base64'
);

function buildPdf(): Buffer {
  const objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 200] >>',
  ];
  let body = '%PDF-1.4\n';
  const offsets = objects.map((object, index) => {
    const offset = body.length;
    body += `${String(index + 1)} 0 obj\n${object}\nendobj\n`;
    return offset;
  });
  const xref = body.length;
  body += `xref\n0 ${String(objects.length + 1)}\n0000000000 65535 f \n`;
  body += offsets.map((offset) => `${String(offset).padStart(10, '0')} 00000 n \n`).join('');
  body += `trailer\n<< /Size ${String(objects.length + 1)} /Root 1 0 R >>\n`;
  body += `startxref\n${String(xref)}\n%%EOF\n`;
  return Buffer.from(body, 'latin1');
}

const PDF = buildPdf();

function beaconScript(id: string): string {
  return `fetch('/eo/beacon?id=${encodeURIComponent(id)}', { keepalive: true, cache: 'no-store' });`;
}

function pageHtml(id: string, title = 'eo page'): string {
  return `<!doctype html>
<html lang="en">
  <head><meta charset="utf-8"><title>${title}</title></head>
  <body>
    <h1 id="eo-page">embedded-only fixture page</h1>
    <script>${beaconScript(id)}</script>
  </body>
</html>`;
}

function anchorHtml(): string {
  return `<!doctype html>
<html lang="en">
  <head><meta charset="utf-8"><title>eo anchor</title></head>
  <body><h1 id="eo-anchor">allowed anchor page</h1></body>
</html>`;
}

/** Long enough, and plain enough, for Reader View to extract it. */
function articleHtml(id: string): string {
  const paragraph = `<p>${'A readable sentence, with commas, and ordinary words. '.repeat(12)}</p>`;
  return `<!doctype html>
<html lang="en">
  <head><meta charset="utf-8"><title>eo article</title></head>
  <body>
    <article><h1>eo article title</h1>${paragraph.repeat(9)}</article>
    <script>${beaconScript(id)}</script>
  </body>
</html>`;
}

/** Asks to be asked before it is left. */
function unloadHtml(id: string): string {
  return `<!doctype html>
<html lang="en">
  <head><meta charset="utf-8"><title>eo unload</title></head>
  <body>
    <h1 id="eo-unload">page that holds its visitor</h1>
    <script>
      addEventListener('beforeunload', (event) => { event.preventDefault(); event.returnValue = 'stay'; });
      ${beaconScript(id)}
    </script>
  </body>
</html>`;
}

/** Waits until this very worker controls the page before saying so. */
function serviceWorkerRegisterHtml(id: string): string {
  return `<!doctype html>
<html lang="en">
  <head><meta charset="utf-8"><title>eo sw pending</title></head>
  <body>
    <script>
      (async () => {
        await navigator.serviceWorker.register('/eo/sw.js?id=${encodeURIComponent(id)}', { scope: '/eo/sw-' });
        await navigator.serviceWorker.ready;
        const mine = () =>
          navigator.serviceWorker.controller?.scriptURL.endsWith('?id=${encodeURIComponent(id)}');
        while (!mine()) {
          await new Promise((resolve) => setTimeout(resolve, 100));
        }
        document.title = 'eo sw ready';
      })().catch((error) => { document.title = 'eo sw failed ' + error; });
    </script>
  </body>
</html>`;
}

function serviceWorkerScript(id: string): string {
  const html = pageHtml(id, 'eo sw answer');
  return `self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (event) => event.waitUntil(self.clients.claim()));
self.addEventListener('fetch', (event) => {
  const url = new URL(event.request.url);
  const own = url.searchParams.get('id') === ${JSON.stringify(id)};
  if (event.request.mode === 'navigate' && own && ['/eo/sw-target', '/eo/sw-later'].includes(url.pathname)) {
    event.respondWith(new Response(${JSON.stringify(html)}, {
      headers: { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store' },
    }));
  }
});
`;
}

interface Reply {
  status: number;
  headers: Record<string, string>;
  body?: string | Buffer;
}

function content(
  contentType: string,
  body: string | Buffer,
  headers: Record<string, string> = {}
): Reply {
  return {
    status: 200,
    headers: {
      'Content-Type': contentType,
      'Cache-Control': 'no-store',
      'Access-Control-Allow-Origin': '*',
      ...headers,
    },
    body,
  };
}

function html(body: string, headers: Record<string, string> = {}): Reply {
  return content('text/html; charset=utf-8', body, headers);
}

function revalidated(reply: Reply, ifNoneMatch: string | undefined): Reply {
  const headers = { ...reply.headers, 'Cache-Control': 'no-cache', ETag: ETAG };
  return ifNoneMatch === ETAG
    ? { status: 304, headers: { 'Cache-Control': 'no-cache', ETag: ETAG } }
    : { ...reply, headers };
}

function route(url: URL, ifNoneMatch: string | undefined): Reply {
  const id = url.searchParams.get('id') ?? 'none';

  switch (url.pathname) {
    case '/eo/ping':
      return content('application/json', JSON.stringify({ status: 'ok' }));
    case '/eo/anchor':
      return html(anchorHtml());
    case '/eo/page':
    case '/eo/post':
    case '/eo/sw-target':
      return html(pageHtml(id));
    case '/eo/beacon':
    case '/eo/timing':
    case '/eo/post-204':
      return { status: 204, headers: { 'Cache-Control': 'no-store' } };
    case '/eo/cached-page':
      return html(pageHtml(id), { 'Cache-Control': 'max-age=3600' });
    case '/eo/revalidate-page':
      return revalidated(html(pageHtml(id)), ifNoneMatch);
    case '/eo/revalidate.pdf':
      return revalidated(content('application/pdf', PDF), ifNoneMatch);
    case '/eo/document.pdf':
      return content('application/pdf', PDF);
    case '/eo/image.png':
      return content('image/png', PIXEL);
    case '/eo/text.txt':
      return content('text/plain; charset=utf-8', 'embedded-only fixture text\n');
    case '/eo/data.json':
      return content('application/json', JSON.stringify({ fixture: 'embedded-only' }));
    case '/eo/script.js':
      return content('application/javascript', 'window.__eoScript = true;');
    case '/eo/image.svg':
      return content(
        'image/svg+xml',
        `<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><script>${beaconScript(id)}</script></svg>`
      );
    case '/eo/feed.rss':
      return content(
        'application/rss+xml',
        '<?xml version="1.0"?><rss version="2.0"><channel><title>eo</title></channel></rss>'
      );
    case '/eo/sheet.xsl':
      return content(
        'text/xsl',
        '<?xml version="1.0"?><xsl:stylesheet version="1.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform"/>'
      );
    case '/eo/unknown-type':
      return content('application/x-unknown-content-type', pageHtml(id));
    case '/eo/article':
      return html(articleHtml(id));
    case '/eo/unload':
      return html(unloadHtml(id));
    case '/eo/sw-later':
      return content('text/plain; charset=utf-8', 'text until the service worker takes over\n');
    case '/eo/attachment':
      return html(pageHtml(id), {
        'Content-Disposition': `attachment; filename="eo-${id.replace(/[^a-z0-9-]/gi, '')}.html"`,
      });
    case '/eo/multiple':
      return { ...html(pageHtml(id)), status: 300 };
    case '/eo/redirect':
      return {
        status: 302,
        headers: { Location: url.searchParams.get('to') ?? '/', 'Cache-Control': 'no-store' },
      };
    case '/eo/sw-register':
      return html(serviceWorkerRegisterHtml(id));
    case '/eo/sw.js':
      return content('application/javascript', serviceWorkerScript(id));
    default:
      return { status: 404, headers: { 'Content-Type': 'text/plain' }, body: 'not-found' };
  }
}

export function createEmbeddedOnlyFixtureRouter(): (
  req: IncomingMessage,
  res: ServerResponse
) => boolean {
  const log = new Map<string, EmbeddedOnlyRequestEntry[]>();

  return (req, res) => {
    const url = new URL(req.url ?? '/', 'http://fixture.invalid');
    if (!url.pathname.startsWith('/eo/')) {
      return false;
    }
    const id = url.searchParams.get('id') ?? 'none';

    if (url.pathname === '/eo/__log') {
      res.writeHead(200, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify(log.get(id) ?? []));
      return true;
    }

    const chunks: Buffer[] = [];
    req.on('data', (chunk: Buffer) => {
      chunks.push(chunk);
    });
    req.on('end', () => {
      const ifNoneMatch = req.headers['if-none-match'];
      const reply = route(url, ifNoneMatch);
      const entries = log.get(id) ?? [];
      if (entries.length < MAX_ENTRIES_PER_ID) {
        entries.push({
          path: url.pathname,
          method: req.method ?? 'GET',
          host: (req.headers.host ?? '').replace(/:\d+$/, '').toLowerCase(),
          status: reply.status,
          at: Date.now(),
          query: Object.fromEntries(url.searchParams),
          ...(ifNoneMatch === undefined ? {} : { ifNoneMatch }),
          body: Buffer.concat(chunks).toString('utf8'),
        });
        log.set(id, entries);
      }
      const headers =
        url.searchParams.get('cache') === '1'
          ? { ...reply.headers, 'Cache-Control': 'max-age=3600' }
          : reply.headers;
      const send = (): void => {
        res.writeHead(reply.status, headers);
        res.end(reply.body);
      };
      if (Number(url.searchParams.get('stallAt')) === entries.length) {
        setTimeout(send, Number(url.searchParams.get('stallMs')));
      } else {
        send();
      }
    });
    return true;
  };
}
