import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, test } from 'node:test';

import { buildLoadTestMessage, runLoadTestReport } from '../../scripts/report-load-test.mjs';
import {
  assertNoYamlValueMatches,
  getJob,
  readWorkflow,
  requireStep,
} from './helpers/workflow-yaml.mjs';

const RUN_URL = 'https://github.com/example/repo/actions/runs/1';

function k6Summary({ p95 = 1.234, failThreshold = false } = {}) {
  return {
    metrics: {
      iterations: { values: { count: 5392, rate: 88.5 } },
      http_reqs: { values: { count: 15000, rate: 246.2 } },
      http_req_duration: {
        values: { 'p(95)': p95 },
        thresholds: { 'p(95)<500': { ok: !failThreshold } },
      },
      requests_latency: { values: { 'p(95)': 2 }, thresholds: { 'p(95)<750': { ok: true } } },
      health_latency: { values: { 'p(99)': 3 }, thresholds: { 'p(99)<100': { ok: true } } },
      errors: { values: { rate: 0.0125 }, thresholds: { 'rate<0.1': { ok: true } } },
    },
  };
}

function harness({ summary, env = {}, responses = [{ ok: true, status: 200 }] } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'openpath-load-report-'));
  const summaryPath = join(dir, 'k6-summary.json');
  if (summary !== undefined) {
    writeFileSync(summaryPath, typeof summary === 'string' ? summary : JSON.stringify(summary));
  }
  const requests = [];
  const logs = [];
  const queue = [...responses];
  return {
    requests,
    logs,
    run: () =>
      runLoadTestReport({
        env: {
          TELEGRAM_BOT_TOKEN: 'bot-secret',
          TELEGRAM_CHAT_ID: '42',
          K6_SUMMARY_JSON: summaryPath,
          LOAD_TEST_OUTCOME: 'success',
          LOAD_TEST_RUN_URL: RUN_URL,
          ...env,
        },
        fetchImpl: async (url, init) => {
          requests.push({ url, body: new URLSearchParams(init.body) });
          const next = queue.length > 1 ? queue.shift() : queue[0];
          if (next instanceof Error) throw next;
          return next;
        },
        sleep: () => Promise.resolve(),
        log: (line) => logs.push(line),
      }),
  };
}

describe('load test Telegram report', () => {
  test('a green run reports every measured result', () => {
    const message = buildLoadTestMessage({
      summary: k6Summary(),
      outcome: 'success',
      runUrl: RUN_URL,
    });

    assert.match(message, /^✅/u);
    assert.match(message, /5392/u);
    assert.match(message, /15000 \(246\.2\/s\)/u);
    assert.match(message, /1\.23 ms/u);
    assert.match(message, /2\.00 ms/u);
    assert.match(message, /3\.00 ms/u);
    assert.match(message, /1\.25 %/u);
    assert.ok(message.includes(RUN_URL));
  });

  test('a breached threshold is red and names the limit', () => {
    const message = buildLoadTestMessage({
      summary: k6Summary({ p95: 900, failThreshold: true }),
      outcome: 'failure',
      runUrl: RUN_URL,
    });

    assert.match(message, /^❌/u);
    assert.match(message, /900\.00 ms.*p\(95\)<500/u);
  });

  test('a run that measured nothing is never reported as green', () => {
    const message = buildLoadTestMessage({ summary: null, outcome: 'success', runUrl: RUN_URL });

    assert.match(message, /^❌/u);
    assert.match(message, /sin resultados/iu);
  });

  test('a failed job is red even when every threshold passed', () => {
    const message = buildLoadTestMessage({
      summary: k6Summary(),
      outcome: 'failure',
      runUrl: RUN_URL,
    });

    assert.match(message, /^❌/u);
  });

  test('sends the message to the configured chat', async () => {
    const report = harness({ summary: k6Summary() });

    assert.equal(await report.run(), 0);
    assert.equal(report.requests.length, 1);
    assert.equal(report.requests[0].url, 'https://api.telegram.org/botbot-secret/sendMessage');
    assert.equal(report.requests[0].body.get('chat_id'), '42');
    assert.match(report.requests[0].body.get('text'), /^✅/u);
  });

  test('a missing or corrupt summary still sends a red message', async () => {
    for (const summary of [undefined, '{broken']) {
      const report = harness({ summary, env: { LOAD_TEST_OUTCOME: 'failure' } });

      assert.equal(await report.run(), 0);
      assert.match(report.requests[0].body.get('text'), /^❌/u);
    }
  });

  test('retries a transient delivery failure', async () => {
    const report = harness({
      summary: k6Summary(),
      responses: [new Error('socket'), { ok: false, status: 502 }, { ok: true, status: 200 }],
    });

    assert.equal(await report.run(), 0);
    assert.equal(report.requests.length, 3);
  });

  test('an undelivered message fails without printing the token', async () => {
    const report = harness({
      summary: k6Summary(),
      responses: [new Error('request to https://api.telegram.org/botbot-secret/ failed')],
    });

    assert.equal(await report.run(), 1);
    assert.ok(!report.logs.join('\n').includes('bot-secret'));
  });

  test('missing credentials fail and name only the variables', async () => {
    const report = harness({ summary: k6Summary(), env: { TELEGRAM_BOT_TOKEN: '' } });

    assert.equal(await report.run(), 1);
    assert.equal(report.requests.length, 0);
    assert.match(report.logs.join('\n'), /TELEGRAM_BOT_TOKEN/u);
  });
});

describe('load test workflow', () => {
  const workflow = readWorkflow('.github/workflows/perf-test.yml');
  const loadTestJob = getJob(workflow, 'load-test', 'perf-test.yml');

  test('installs a pinned k6 verified by digest', () => {
    const installStep = requireStep(loadTestJob, 'Install k6');
    assert.match(String(installStep.env?.K6_VERSION ?? ''), /^v\d+\.\d+\.\d+$/u);
    assert.match(String(installStep.env?.K6_SHA256 ?? ''), /^[0-9a-f]{64}$/u);
    assert.ok(installStep.run.includes('sha256sum --check'));
    assertNoYamlValueMatches(workflow, 'dl.k6.io', 'the k6 apt signing key rotates without notice');
  });

  test('a breached k6 threshold fails the step despite the tee pipe', () => {
    const runStep = requireStep(loadTestJob, 'Run k6 load test');
    assert.match(runStep.run, /set -o pipefail\nmkdir -p perf-results\nk6 run /u);
  });

  test('reports after every run, including failed ones', () => {
    const report = requireStep(loadTestJob, 'Report results to Telegram');

    assert.equal(report.if, 'always()');
    assert.equal(report.env?.LOAD_TEST_OUTCOME, '${{ job.status }}');
    assert.equal(report.run, 'node scripts/report-load-test.mjs');
  });

  test('k6 exports the percentile the health threshold and report use', () => {
    const script = readFileSync(
      new URL('../../api/tests/load/load-test.js', import.meta.url),
      'utf8'
    );

    assert.match(script, /summaryTrendStats: \[[^\]]*'p\(99\)'/u);
  });
});
