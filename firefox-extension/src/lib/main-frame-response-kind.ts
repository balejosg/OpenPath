/**
 * Pure classification of a top-level (`main_frame`) response, from its status
 * and headers:
 * - `ignore`: there is no page to decide about here;
 * - `page`: the browser may render it as a web page;
 * - `document`: a file it shows or downloads without running it as a page.
 * Anything doubtful is a `page`.
 */
export type MainFrameResponseKind = 'ignore' | 'page' | 'document';

export interface MainFrameResponseHeaders {
  statusCode: number;
  responseHeaders?: readonly { name: string; value?: string | undefined }[] | undefined;
}

/** Followed (not shown) when they carry a `Location`. */
const REDIRECT_STATUSES = new Set([301, 302, 303, 307, 308]);
/** No body to show. A 304 is followed by a merged event with the stored headers. */
const BODILESS_STATUSES = new Set([204, 205, 304]);
const PAGE_TYPES = new Set([
  'text/html',
  'application/xhtml+xml',
  'text/xml',
  'application/xml',
  'image/svg+xml',
  'text/xsl',
  'multipart/x-mixed-replace',
  // Firefox treats these as "no type" and sniffs the body.
  'unknown/unknown',
  'application/unknown',
  'application/x-unknown-content-type',
  '*/*',
]);
const MEDIA_TYPE_PATTERN = /^[!#$%&'*+.^_`|~0-9a-z-]+\/[!#$%&'*+.^_`|~0-9a-z-]+$/;
const QUOTED_STRING_PATTERN = /"(?:[^"\\]|\\.)*"/g;

function headerValues(input: MainFrameResponseHeaders, name: string): string[] {
  return (input.responseHeaders ?? [])
    .filter((header) => header.name.toLowerCase() === name)
    .map((header) => header.value ?? '');
}

function firstToken(value: string): string {
  return (value.split(';')[0] ?? '').trim().toLowerCase();
}

function isPageContentType(value: string): boolean {
  const type = firstToken(value);
  return !MEDIA_TYPE_PATTERN.test(type) || PAGE_TYPES.has(type) || type.endsWith('+xml');
}

export function classifyMainFrameResponse(input: MainFrameResponseHeaders): MainFrameResponseKind {
  if (BODILESS_STATUSES.has(input.statusCode)) {
    return 'ignore';
  }
  if (
    REDIRECT_STATUSES.has(input.statusCode) &&
    headerValues(input, 'location').some((value) => value.trim().length > 0)
  ) {
    return 'ignore';
  }
  if (
    headerValues(input, 'content-disposition').some((value) => firstToken(value) === 'attachment')
  ) {
    return 'document';
  }

  // Firefox merges repeated headers into one comma-joined value; quoted
  // parameters are blanked first so their commas do not split it.
  const contentTypes = headerValues(input, 'content-type').flatMap((value) =>
    value.replace(QUOTED_STRING_PATTERN, '""').split(',')
  );
  return contentTypes.length === 0 || contentTypes.some(isPageContentType) ? 'page' : 'document';
}
