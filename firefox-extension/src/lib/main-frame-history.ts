import { extractHostname } from './path-blocking.js';

/**
 * What Firefox did with the current main-frame navigation of each tab, as far as
 * the blocked screen needs to know it. One record per open tab.
 */
/** NS_BINDING_ABORTED and NS_ERROR_ABORT, as names or as webNavigation words them. */
const ABORTED_ERRORS = new Set([
  'NS_BINDING_ABORTED',
  'NS_ERROR_ABORT',
  'Error code 2152398850',
  'Error code 2147500036',
]);

interface MainFrameRecord {
  requestId: string;
  url: string;
  /** The browser itself turned the requested `http:` address into `url`. */
  upgraded: boolean;
  /**
   * `pending`: the load failed and Firefox is about to commit its error page.
   * `shown`: that error page is the history entry on screen.
   */
  errorPage: 'none' | 'pending' | 'shown';
}

/** Firefox commits its error page within milliseconds of reporting the failure. */
const ERROR_PAGE_TIMEOUT_MS = 1000;

export interface MainFrameHistory {
  noteRequest: (details: { tabId: number; requestId: string; url: string }) => void;
  noteRedirect: (details: {
    tabId: number;
    requestId: string;
    url: string;
    redirectUrl: string;
    statusCode: number;
  }) => void;
  /**
   * A `webNavigation` failure. It precedes the commit of the error page, while the
   * `webRequest` report of the same failure can arrive after it.
   */
  noteError: (details: { tabId: number; url: string; error?: string }) => void;
  noteCommitted: (details: { tabId: number; url: string }) => void;
  /** The address asked for in this tab, when `url` is only its https upgrade. */
  requestedUrl: (tabId: number, url: string) => string;
  /**
   * Whether `tabs.update` may replace the current entry because it only holds a
   * failed load of `hostname`. Waits for an error page that is on its way: covering
   * it earlier races it, and it then stays in the history.
   */
  settleFailedLoad: (tabId: number, hostname: string) => Promise<boolean>;
  disposeTab: (tabId: number) => void;
}

function withoutHash(url: string): string {
  const hashStart = url.indexOf('#');
  return hashStart === -1 ? url : url.slice(0, hashStart);
}

/** An internal redirect has no status code; a server redirect is never an upgrade. */
function isBrowserUpgrade(url: string, redirectUrl: string, statusCode: number): boolean {
  return (
    statusCode === 0 &&
    url.startsWith('http:') &&
    withoutHash(redirectUrl) === withoutHash(url.replace(/^http:/, 'https:'))
  );
}

export function createMainFrameHistory(
  options: { errorPageTimeoutMs?: number } = {}
): MainFrameHistory {
  const errorPageTimeoutMs = options.errorPageTimeoutMs ?? ERROR_PAGE_TIMEOUT_MS;
  const tabs = new Map<number, MainFrameRecord>();
  const waiting = new Map<number, Set<(shown: boolean) => void>>();

  function answerWaiting(tabId: number, shown: boolean): void {
    const answers = waiting.get(tabId);
    waiting.delete(tabId);
    answers?.forEach((answer) => {
      answer(shown);
    });
  }

  function errorPageCommitted(tabId: number): Promise<boolean> {
    return new Promise((resolve) => {
      const answers = waiting.get(tabId) ?? new Set();
      const timeout = setTimeout(() => {
        answers.delete(answer);
        resolve(false);
      }, errorPageTimeoutMs);
      function answer(shown: boolean): void {
        clearTimeout(timeout);
        resolve(shown);
      }
      answers.add(answer);
      waiting.set(tabId, answers);
    });
  }

  function currentRequest(tabId: number, requestId: string): MainFrameRecord | null {
    const record = tabs.get(tabId);
    return record?.requestId === requestId ? record : null;
  }

  return {
    noteRequest: ({ tabId, requestId, url }): void => {
      // A redirect keeps its request id and was already noted.
      if (tabId < 0 || currentRequest(tabId, requestId)) {
        return;
      }
      tabs.set(tabId, { requestId, url, upgraded: false, errorPage: 'none' });
      answerWaiting(tabId, false);
    },
    noteRedirect: ({ tabId, requestId, url, redirectUrl, statusCode }): void => {
      const record = currentRequest(tabId, requestId);
      if (record) {
        record.upgraded = isBrowserUpgrade(url, redirectUrl, statusCode);
        record.url = redirectUrl;
      }
    },
    noteError: ({ tabId, url, error }): void => {
      const record = tabs.get(tabId);
      // An aborted load gets no error page.
      if (
        record &&
        withoutHash(url) === withoutHash(record.url) &&
        !ABORTED_ERRORS.has(error ?? '')
      ) {
        record.errorPage = 'pending';
      }
    },
    noteCommitted: ({ tabId, url }): void => {
      const record = tabs.get(tabId);
      if (!record) {
        return;
      }
      const shown = record.errorPage === 'pending' && withoutHash(url) === withoutHash(record.url);
      record.errorPage = shown ? 'shown' : 'none';
      answerWaiting(tabId, shown);
    },
    requestedUrl: (tabId, url): string => {
      const record = tabs.get(tabId);
      return record?.upgraded && withoutHash(url) === withoutHash(record.url)
        ? url.replace(/^https:/, 'http:')
        : url;
    },
    settleFailedLoad: async (tabId, hostname): Promise<boolean> => {
      const record = tabs.get(tabId);
      if (!record || extractHostname(record.url) !== hostname.trim().toLowerCase()) {
        return false;
      }
      return record.errorPage === 'pending'
        ? errorPageCommitted(tabId)
        : record.errorPage === 'shown';
    },
    disposeTab: (tabId): void => {
      tabs.delete(tabId);
      answerWaiting(tabId, false);
    },
  };
}
