#!/usr/bin/env node
/**
 * select-ci-lanes.mjs - One tested rule for which CI lanes a change selects.
 *
 * The lane catalog is data in scripts/lib/ci-lane-catalog.mjs. This module
 * matches changed files against it, publishes the same workflow outputs the
 * inline shell did, and fails closed (every lane selected) when it cannot decide.
 *
 * The command line is called by the three workflows' "Detect changed paths"
 * steps. Git access goes through the injected `gitExec` function so the core is
 * testable without a live repository.
 */
import { spawnSync } from 'node:child_process';
import { appendFileSync } from 'node:fs';
import process from 'node:process';

import { CI_LANE_CATALOG, CI_PATH_GROUPS } from './lib/ci-lane-catalog.mjs';
import { selectWindowsStudentPolicySseGroupWithReason } from './select-windows-student-policy-sse-group.mjs';

const DEFAULT_SSE_NOT_SELECTED_REASON =
  'Windows Student Policy not selected; target-platform lane not required for this diff.';
const RELEASE_INFRA_ONLY_REASON =
  'Release-infrastructure-only diff: target-platform lanes skipped by contract.';

export function matchesCiRule(file, rule) {
  if (rule.prefix !== undefined) {
    return file.startsWith(rule.prefix);
  }
  if (rule.exact !== undefined) {
    return file === rule.exact;
  }
  if (rule.pattern !== undefined) {
    return rule.pattern.test(file);
  }
  if (rule.group !== undefined) {
    return CI_PATH_GROUPS[rule.group].some((groupRule) => matchesCiRule(file, groupRule));
  }

  throw new Error(`invalid lane rule: ${JSON.stringify(rule)}`);
}

export function describeCiRule(rule) {
  if (rule.prefix !== undefined) return `prefix:${rule.prefix}`;
  if (rule.exact !== undefined) return `exact:${rule.exact}`;
  if (rule.pattern !== undefined) return `pattern:${rule.pattern.source}`;
  if (rule.group !== undefined) return `group:${rule.group}`;
  return 'invalid';
}

export function firstCiRuleMatch(file, rules) {
  for (const rule of rules) {
    if (matchesCiRule(file, rule)) {
      return describeCiRule(rule);
    }
  }

  return null;
}

function firstLaneMatch(files, rules) {
  for (const file of files) {
    const rule = firstCiRuleMatch(file, rules);
    if (rule) {
      return { file, rule };
    }
  }

  return null;
}

function sseSelection(files, override) {
  return selectWindowsStudentPolicySseGroupWithReason(files, { override: override || 'auto' });
}

function summaryLinesFor({ workflow, event, outputs, baseSha, baseReason, changedFiles }) {
  if (workflow !== 'e2e-tests') {
    return [];
  }

  if (event === 'workflow_dispatch') {
    return [
      '### E2E Route Selection',
      '',
      '- Release infrastructure only: false',
      `- Windows Student Policy selected: ${outputs.windows_student_policy}`,
      `- Windows Captive Portal selected: ${outputs.windows_captive_portal}`,
      `- Windows Student Policy SSE group: ${outputs.windows_student_policy_sse_group}`,
      `- Windows Student Policy SSE routing reason: ${outputs.windows_student_policy_sse_reason}`,
    ];
  }

  const reason = baseReason || (changedFiles === null ? 'push diff base was not resolved' : '');
  const lines = [
    '### E2E Route Selection',
    '',
    `- Release infrastructure only: ${outputs.release_infra_only}`,
  ];

  if (outputs.release_infra_only === 'true') {
    lines.push(`- ${RELEASE_INFRA_ONLY_REASON}`);
  }

  lines.push(
    `- Diff base: ${baseSha || 'none'}`,
    `- Diff base reason: ${reason}`,
    `- Linux E2E selected: ${outputs.linux_e2e}`,
    `- Windows E2E selected: ${outputs.windows_e2e}`,
    `- Linux Student Policy selected: ${outputs.linux_student_policy}`,
    `- Windows Student Policy selected: ${outputs.windows_student_policy}`,
    `- Windows Captive Portal selected: ${outputs.windows_captive_portal}`,
    `- Linux Contract Scenarios selected: ${outputs.linux_contract_scenarios}`,
    `- Windows Contract Scenarios selected: ${outputs.windows_contract_scenarios}`,
    `- Windows Student Policy SSE group: ${outputs.windows_student_policy_sse_group}`,
    `- Windows Student Policy SSE routing reason: ${outputs.windows_student_policy_sse_reason}`
  );

  return lines;
}

function buildResult({ workflow, event, outputs, matches, baseSha, baseReason, changedFiles }) {
  return {
    outputs,
    matches,
    summaryLines: summaryLinesFor({
      workflow,
      event,
      outputs,
      baseSha,
      baseReason,
      changedFiles,
    }),
  };
}

/**
 * @param {object} input
 * @param {'e2e-tests'|'ci'|'installer-contracts'} input.workflow
 * @param {'push'|'pull_request'|'workflow_dispatch'} [input.event]
 * @param {string[]|null} [input.changedFiles] - null when the diff could not be computed
 * @param {string} [input.baseReason]
 * @param {string} [input.baseSha]
 * @param {{platform?: string, suite?: string, sseGroup?: string}} [input.manual]
 * @returns {{outputs: Record<string,string>, summaryLines: string[], matches: Array<{output: string, file: string, rule: string}>}}
 */
export function selectCiLanes({
  workflow,
  event = 'push',
  changedFiles = null,
  baseReason = '',
  baseSha = '',
  manual = {},
}) {
  const catalog = CI_LANE_CATALOG[workflow];
  if (!catalog) {
    throw new Error(`unknown workflow: ${workflow}`);
  }
  if (changedFiles !== null && !Array.isArray(changedFiles)) {
    throw new Error('changedFiles must be an array or null');
  }

  const outputs = {};
  if (catalog.releaseInfraOnly) {
    outputs[catalog.releaseInfraOnly.output] = 'false';
  }
  for (const lane of catalog.lanes) {
    outputs[lane.output] = 'false';
  }
  const matches = [];

  if (event === 'workflow_dispatch') {
    if (workflow === 'e2e-tests') {
      const platform = manual.platform || 'windows';
      const suite = manual.suite || 'student-policy';

      for (const lane of catalog.lanes) {
        const matrix = catalog.manualMatrix[lane.output];
        if (matrix.platforms.includes(platform) && matrix.suites.includes(suite)) {
          outputs[lane.output] = 'true';
          matches.push({ output: lane.output, file: '(workflow_dispatch)', rule: 'manualMatrix' });
        }
      }

      const sse = sseSelection([], manual.sseGroup);
      outputs.windows_student_policy_sse_group = sse.group;
      outputs.windows_student_policy_sse_reason = sse.reason;
    } else {
      for (const lane of catalog.lanes) {
        outputs[lane.output] = 'true';
        matches.push({ output: lane.output, file: '(workflow_dispatch)', rule: 'manualMatrix' });
      }
    }

    return buildResult({ workflow, event, outputs, matches, baseSha, baseReason, changedFiles });
  }

  if (changedFiles === null) {
    for (const lane of catalog.lanes) {
      outputs[lane.output] = 'true';
    }

    if (workflow === 'e2e-tests') {
      outputs.windows_student_policy_sse_group = 'full';
      outputs.windows_student_policy_sse_reason =
        `Push diff base unavailable (${baseReason || 'push diff base was not resolved'}); ` +
        'selecting every E2E lane for full coverage.';
    }

    return buildResult({ workflow, event, outputs, matches, baseSha, baseReason, changedFiles });
  }

  if (catalog.releaseInfraOnly) {
    const releaseRules = CI_PATH_GROUPS[catalog.releaseInfraOnly.group];
    const releaseOnly =
      changedFiles.length > 0 &&
      changedFiles.every((file) => firstCiRuleMatch(file, releaseRules) !== null);

    outputs[catalog.releaseInfraOnly.output] = releaseOnly ? 'true' : 'false';

    if (releaseOnly) {
      const match = firstLaneMatch(changedFiles, releaseRules);
      if (match) {
        matches.push({ output: catalog.releaseInfraOnly.output, ...match });
      }
      outputs.windows_student_policy_sse_group = 'full';
      outputs.windows_student_policy_sse_reason = RELEASE_INFRA_ONLY_REASON;
      return buildResult({ workflow, event, outputs, matches, baseSha, baseReason, changedFiles });
    }
  }

  for (const lane of catalog.lanes) {
    const match = firstLaneMatch(changedFiles, lane.rules);
    if (match) {
      outputs[lane.output] = 'true';
      matches.push({ output: lane.output, ...match });
    }
  }

  if (workflow === 'e2e-tests') {
    if (outputs.windows_student_policy === 'true') {
      const sse = sseSelection(changedFiles, 'auto');
      outputs.windows_student_policy_sse_group = sse.group;
      outputs.windows_student_policy_sse_reason = sse.reason;
    } else {
      outputs.windows_student_policy_sse_group = 'full';
      outputs.windows_student_policy_sse_reason = DEFAULT_SSE_NOT_SELECTED_REASON;
    }
  }

  return buildResult({ workflow, event, outputs, matches, baseSha, baseReason, changedFiles });
}

function sanitizeMessage(value) {
  return String(value ?? '')
    .replace(/\r?\n/g, ' ')
    .trim();
}

function parseArgs(argv) {
  const args = {
    workflow: '',
    event: process.env.GITHUB_EVENT_NAME || 'push',
    baseSha: '',
    prBaseSha: '',
    prHeadSha: '',
    headSha: process.env.GITHUB_SHA || 'HEAD',
    baseReason: '',
    manualPlatform: process.env.MANUAL_PLATFORM || '',
    manualSuite: process.env.MANUAL_SUITE || '',
    manualSseGroup: process.env.MANUAL_SSE_GROUP || 'auto',
    output: '',
    summary: '',
  };

  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    const value = () => {
      const next = argv[index + 1];
      if (next === undefined) {
        throw new Error(`${arg} requires a value`);
      }
      index += 1;
      return next;
    };

    if (arg === '--workflow') {
      args.workflow = value();
    } else if (arg === '--event') {
      args.event = value();
    } else if (arg === '--base-sha') {
      args.baseSha = value();
    } else if (arg === '--pr-base-sha') {
      args.prBaseSha = value();
    } else if (arg === '--pr-head-sha') {
      args.prHeadSha = value();
    } else if (arg === '--head-sha') {
      args.headSha = value();
    } else if (arg === '--base-reason') {
      args.baseReason = value();
    } else if (arg === '--manual-platform') {
      args.manualPlatform = value();
    } else if (arg === '--manual-suite') {
      args.manualSuite = value();
    } else if (arg === '--manual-sse-group') {
      args.manualSseGroup = value();
    } else if (arg === '--output') {
      args.output = value();
    } else if (arg === '--summary') {
      args.summary = value();
    } else {
      throw new Error(`unknown argument: ${arg}`);
    }
  }

  return args;
}

function splitFiles(text) {
  return String(text ?? '')
    .split(/\r?\n/)
    .map((file) => file.trim())
    .filter(Boolean);
}

function gitExec(args) {
  const result = spawnSync('git', args, { cwd: process.cwd(), encoding: 'utf8' });
  if (result.status !== 0) {
    throw new Error(`git ${args.join(' ')} failed: ${sanitizeMessage(result.stderr)}`);
  }

  return result.stdout;
}

function computeChangedFiles(args) {
  if (args.event === 'workflow_dispatch') {
    return null;
  }

  const pullRequest = args.event === 'pull_request';
  const baseSha = pullRequest ? args.prBaseSha : args.baseSha;
  const headSha = pullRequest ? args.prHeadSha || args.headSha : args.headSha;

  if (!baseSha) {
    return null;
  }

  const diffFiles = splitFiles(gitExec(['diff', '--name-only', baseSha, headSha]));
  if (diffFiles.length > 0) {
    return diffFiles;
  }

  return splitFiles(gitExec(['show', '--pretty=', '--name-only', headSha]));
}

function printChangedFiles({ workflow, event, changedFiles }) {
  if (event === 'workflow_dispatch') {
    return;
  }

  process.stdout.write('Changed files:\n');
  if (changedFiles === null) {
    process.stdout.write(
      workflow === 'e2e-tests'
        ? '(all E2E lanes selected because the push diff base is unavailable)\n'
        : '(none)\n'
    );
    return;
  }
  if (changedFiles.length === 0) {
    process.stdout.write('(none)\n');
    return;
  }

  process.stdout.write(`${changedFiles.join('\n')}\n`);
}

function writeResult({ result, outputPath, summaryPath }) {
  const outputText = `${Object.entries(result.outputs)
    .map(([name, value]) => `${name}=${value}`)
    .join('\n')}\n`;

  if (outputPath) {
    appendFileSync(outputPath, outputText);
  } else {
    process.stdout.write(outputText);
  }

  const lines = [...result.summaryLines];
  if (result.matches.length > 0) {
    if (lines.length > 0) {
      lines.push('');
    }
    for (const match of result.matches) {
      lines.push(`- ${match.output}: ${match.file} (${match.rule})`);
    }
  }

  if (lines.length === 0) {
    return;
  }

  const summaryText = `${lines.join('\n')}\n`;
  if (summaryPath) {
    appendFileSync(summaryPath, summaryText);
  } else {
    process.stdout.write(summaryText);
  }
}

function main() {
  let args;
  try {
    args = parseArgs(process.argv.slice(2));
  } catch (error) {
    process.stderr.write(`select-ci-lanes: ${sanitizeMessage(error.message)}\n`);
    process.exit(1);
  }

  if (!CI_LANE_CATALOG[args.workflow]) {
    process.stderr.write(`select-ci-lanes: unknown workflow: ${args.workflow}\n`);
    process.exit(1);
  }

  let changedFiles = null;
  let errorMessage = '';

  try {
    changedFiles = computeChangedFiles(args);
  } catch (error) {
    errorMessage = sanitizeMessage(error.message);
  }

  let baseReason = args.baseReason;
  const summaryBaseSha = args.event === 'pull_request' ? args.prBaseSha : args.baseSha;
  if (!baseReason) {
    if (args.event === 'pull_request') {
      baseReason = 'pull_request base';
    } else if (!args.baseSha) {
      baseReason = 'push diff base was not resolved';
    }
  }

  let result;
  if (errorMessage) {
    result = selectCiLanes({
      workflow: args.workflow,
      event: 'push',
      changedFiles: null,
      baseReason: `lane selection failed (${errorMessage})`,
      baseSha: summaryBaseSha,
      manual: {
        platform: args.manualPlatform,
        suite: args.manualSuite,
        sseGroup: args.manualSseGroup,
      },
    });
    result.summaryLines.push(`- Lane selection error: ${errorMessage}`);
  } else {
    result = selectCiLanes({
      workflow: args.workflow,
      event: args.event,
      changedFiles,
      baseReason,
      baseSha: summaryBaseSha,
      manual: {
        platform: args.manualPlatform,
        suite: args.manualSuite,
        sseGroup: args.manualSseGroup,
      },
    });
  }

  printChangedFiles({ workflow: args.workflow, event: args.event, changedFiles });
  writeResult({ result, outputPath: args.output, summaryPath: args.summary });
}

if (import.meta.url === `file://${process.argv[1]}`) {
  main();
}
