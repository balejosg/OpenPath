#!/usr/bin/env node

/**
 * Sends the result of a k6 load test run to Telegram, whatever the result was.
 *
 * Invoked by: .github/workflows/perf-test.yml (always, as its last step).
 * Env: TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID, optional TELEGRAM_API_BASE,
 *      K6_SUMMARY_JSON, LOAD_TEST_OUTCOME (GitHub job.status), LOAD_TEST_RUN_URL.
 */
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const SEND_ATTEMPTS = 3;
const RETRY_DELAY_MS = 5000;

const milliseconds = (value) => `${value.toFixed(2)} ms`;
const percentage = (value) => `${(value * 100).toFixed(2)} %`;

const MEASURES = [
  { label: 'HTTP p95', metric: 'http_req_duration', key: 'p(95)', format: milliseconds },
  { label: '/api/config p95', metric: 'requests_latency', key: 'p(95)', format: milliseconds },
  { label: '/health p99', metric: 'health_latency', key: 'p(99)', format: milliseconds },
  { label: 'Errores', metric: 'errors', key: 'rate', format: percentage },
];

function metricValue(summary, metric, key) {
  const value = summary?.metrics?.[metric]?.values?.[key];
  return typeof value === 'number' && Number.isFinite(value) ? value : null;
}

function describeMeasure(summary, { label, metric, key, format }) {
  const value = metricValue(summary, metric, key);
  const thresholds = Object.entries(summary.metrics?.[metric]?.thresholds ?? {});
  const breached = thresholds.some(([, result]) => result?.ok === false);
  const limits = thresholds.map(([limit]) => limit).join(', ');
  const mark = breached ? '❌' : '•';

  return {
    breached,
    line: `${mark} ${label}: ${value === null ? 'n/d' : format(value)}${limits ? ` (límite ${limits})` : ''}`,
  };
}

export function buildLoadTestMessage({ summary, outcome, runUrl }) {
  const iterations = metricValue(summary, 'iterations', 'count');
  const footer = runUrl ? ['', runUrl] : [];

  if (iterations === null) {
    return [
      '❌ Prueba de carga: sin resultados',
      `La ejecución terminó (${outcome || 'desconocido'}) sin llegar a medir la API.`,
      ...footer,
    ].join('\n');
  }

  const measures = MEASURES.map((measure) => describeMeasure(summary, measure));
  const passed = outcome === 'success' && !measures.some(({ breached }) => breached);
  const requests = metricValue(summary, 'http_reqs', 'count');
  const requestRate = metricValue(summary, 'http_reqs', 'rate');
  const requestText =
    requests === null
      ? 'n/d'
      : `${requests}${requestRate === null ? '' : ` (${requestRate.toFixed(1)}/s)`}`;

  return [
    `${passed ? '✅' : '❌'} Prueba de carga: ${passed ? 'correcta' : 'fallida'}`,
    `• Iteraciones: ${iterations}`,
    `• Peticiones: ${requestText}`,
    ...measures.map(({ line }) => line),
    ...footer,
  ].join('\n');
}

function readSummary(path, log) {
  try {
    return JSON.parse(readFileSync(path, 'utf8'));
  } catch {
    log(`Load test report: no readable k6 summary at ${path}`);
    return null;
  }
}

async function sendMessage({ url, chatId, text, fetchImpl }) {
  try {
    const response = await fetchImpl(url, {
      method: 'POST',
      headers: { 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams({ chat_id: chatId, text }).toString(),
      signal: AbortSignal.timeout(15_000),
    });
    return response.ok ? null : `HTTP ${response.status}`;
  } catch {
    // Transport errors can echo the request URL, which carries the bot token.
    return 'network error';
  }
}

export async function runLoadTestReport({
  env = process.env,
  fetchImpl = fetch,
  sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
  log = console.log,
} = {}) {
  const token = (env.TELEGRAM_BOT_TOKEN ?? '').trim();
  const chatId = (env.TELEGRAM_CHAT_ID ?? '').trim();
  const missing = [
    ...(token ? [] : ['TELEGRAM_BOT_TOKEN']),
    ...(chatId ? [] : ['TELEGRAM_CHAT_ID']),
  ];

  if (missing.length > 0) {
    log(`::error::Load test report not sent: missing ${missing.join(', ')}`);
    return 1;
  }

  const apiBase = (env.TELEGRAM_API_BASE ?? '').trim() || 'https://api.telegram.org';
  const text = buildLoadTestMessage({
    summary: readSummary(env.K6_SUMMARY_JSON || 'perf-results/k6-summary.json', log),
    outcome: env.LOAD_TEST_OUTCOME ?? '',
    runUrl: env.LOAD_TEST_RUN_URL ?? '',
  });
  const url = `${apiBase.replace(/\/+$/u, '')}/bot${token}/sendMessage`;

  let failure = null;
  for (let attempt = 1; attempt <= SEND_ATTEMPTS; attempt += 1) {
    failure = await sendMessage({ url, chatId, text, fetchImpl });
    if (failure === null) {
      log('Load test report sent to Telegram');
      return 0;
    }
    if (attempt < SEND_ATTEMPTS) await sleep(RETRY_DELAY_MS);
  }

  log(`::error::Load test report not sent after ${SEND_ATTEMPTS} attempts (${failure})`);
  return 1;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  process.exitCode = await runLoadTestReport();
}
