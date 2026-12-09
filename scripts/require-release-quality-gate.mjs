#!/usr/bin/env node

import { execFileSync } from 'node:child_process';
import { appendFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

function parseArgs(argv) {
  const requirements = [];
  const options = {
    mode: 'gate',
    pollSeconds: 30,
    repo: process.env.GITHUB_REPOSITORY ?? '',
    sha: '',
    timeoutMinutes: 90,
  };

  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];
    const next = argv[index + 1];

    if (arg === '--mode' && next) {
      if (next !== 'gate' && next !== 'watch') {
        throw new Error(`Invalid --mode value "${next}". Expected "gate" or "watch".`);
      }
      options.mode = next;
      index += 1;
      continue;
    }
    if (arg === '--repo' && next) {
      options.repo = next;
      index += 1;
      continue;
    }
    if (arg === '--sha' && next) {
      options.sha = next;
      index += 1;
      continue;
    }
    if (arg === '--require' && next) {
      const [workflowName, jobName] = next.split('::');
      if (!workflowName || !jobName) {
        throw new Error(`Invalid --require value "${next}". Expected "Workflow Name::Job Name".`);
      }
      requirements.push({ workflowName, jobName });
      index += 1;
      continue;
    }
    if (arg === '--timeout-minutes' && next) {
      options.timeoutMinutes = Number(next);
      index += 1;
      continue;
    }
    if (arg === '--poll-seconds' && next) {
      options.pollSeconds = Number(next);
      index += 1;
      continue;
    }
    throw new Error(`Unknown or incomplete argument: ${arg}`);
  }

  if (!options.repo) {
    throw new Error('GITHUB_REPOSITORY or --repo is required.');
  }
  if (!options.sha) {
    throw new Error('--sha is required.');
  }
  if (requirements.length === 0) {
    throw new Error('At least one --require "Workflow Name::Job Name" pair is required.');
  }
  if (!Number.isFinite(options.timeoutMinutes) || options.timeoutMinutes <= 0) {
    throw new Error('--timeout-minutes must be a positive number.');
  }
  if (!Number.isFinite(options.pollSeconds) || options.pollSeconds <= 0) {
    throw new Error('--poll-seconds must be a positive number.');
  }

  return { ...options, requirements };
}

function ghJson(args) {
  try {
    const output = execFileSync('gh', args, {
      encoding: 'utf8',
      stdio: ['ignore', 'pipe', 'pipe'],
    });

    return JSON.parse(output);
  } catch (error) {
    const stderr = error.stderr?.toString?.() ?? '';
    const stdout = error.stdout?.toString?.() ?? '';
    throw new Error(`gh ${args.join(' ')} failed.\n${stderr || stdout || error.message}`);
  }
}

function sleep(ms) {
  return new Promise((resolve) => {
    setTimeout(resolve, ms);
  });
}

function newestMatchingRun(runs, sha) {
  return runs
    .filter((run) => run.headSha === sha)
    .sort((left, right) => String(right.createdAt).localeCompare(String(left.createdAt)))[0];
}

function selectRunForRequirement(runs, sha, currentRunId) {
  if (currentRunId) {
    const currentRun = runs.find(
      (run) => String(run.databaseId) === currentRunId && run.headSha === sha
    );
    if (currentRun) {
      return currentRun;
    }
  }

  return newestMatchingRun(runs, sha);
}

function listWorkflowRuns({
  repo,
  workflowName,
  sha,
  useCommitFilter,
  ghJson: ghJsonImpl = ghJson,
}) {
  const args = [
    'run',
    'list',
    '--repo',
    repo,
    '--workflow',
    workflowName,
    '--limit',
    '20',
    '--json',
    'databaseId,status,conclusion,headSha,createdAt,url,workflowName',
  ];

  if (useCommitFilter) {
    args.splice(6, 0, '--commit', sha);
  }

  return ghJsonImpl(args);
}

async function waitForRequirement({
  repo,
  sha,
  workflowName,
  jobName,
  currentRunId,
  timeoutAt,
  pollSeconds,
}) {
  while (Date.now() < timeoutAt) {
    // Prefer the narrow GH CLI query, then fall back to filtering recent workflow runs.
    // GitHub occasionally returns no rows for --commit immediately after a workflow
    // completes even though run view/check-runs already expose the correct headSha.
    // When the gate runs inside the release run itself (a workflow_call job), prefer
    // that current run so the in-run summary job can be observed deterministically.
    let runs = listWorkflowRuns({ repo, workflowName, sha, useCommitFilter: true });
    let run = selectRunForRequirement(runs, sha, currentRunId);

    if (!run) {
      runs = listWorkflowRuns({ repo, workflowName, sha, useCommitFilter: false });
      run = selectRunForRequirement(runs, sha, currentRunId);
    }

    if (!run) {
      console.log(`Waiting for ${workflowName} on ${sha}...`);
      await sleep(pollSeconds * 1000);
      continue;
    }

    // Then it uses `gh run view` to require the canonical summary job conclusion.
    const details = ghJson([
      'run',
      'view',
      String(run.databaseId),
      '--repo',
      repo,
      '--json',
      'status,conclusion,headSha,jobs,url,workflowName',
    ]);

    // A run that is still in progress normally has to finish before its summary job
    // can be trusted. The exception is the current run: a workflow_call consumer may
    // require a completed summary job of its own caller run. Fall through to the
    // conclusion check only when that exact job already finished.
    if (details.status !== 'completed') {
      const currentRunJob =
        String(run.databaseId) === currentRunId
          ? details.jobs?.find((candidate) => candidate.name === jobName)
          : undefined;

      if (!currentRunJob || currentRunJob.status !== 'completed') {
        console.log(`Waiting for ${workflowName} on ${sha}: ${details.status}`);
        await sleep(pollSeconds * 1000);
        continue;
      }
    }

    const job = details.jobs?.find((candidate) => candidate.name === jobName);
    if (!job) {
      throw new Error(`${workflowName} did not publish required summary job "${jobName}".`);
    }
    if (job.conclusion !== 'success') {
      throw new Error(
        `${workflowName} / ${jobName} concluded "${job.conclusion}" for ${sha}: ${details.url}`
      );
    }

    console.log(`Release gate satisfied: ${workflowName} / ${jobName} (${details.url})`);
    return {
      workflowName,
      jobName,
      conclusion: job.conclusion,
      url: details.url,
    };
  }

  throw new Error(`Timed out waiting for ${workflowName} / ${jobName} on ${sha}.`);
}

export function classifyRequirementState(runDetails, jobName) {
  if (runDetails.status !== 'completed') {
    return 'pending';
  }

  const job = runDetails.jobs?.find((candidate) => candidate.name === jobName);
  if (!job) {
    return 'failure';
  }

  return job.conclusion === 'success' ? 'success' : 'failure';
}

export async function watchRequirements({
  repo,
  sha,
  requirements,
  timeoutAt,
  pollSeconds,
  ghJson: ghJsonImpl = ghJson,
  sleep: sleepImpl = sleep,
  now = Date.now,
}) {
  const settled = new Set();
  const requirementKey = (requirement) => `${requirement.workflowName}::${requirement.jobName}`;

  while (now() < timeoutAt) {
    const failures = [];
    const pending = [];

    for (const requirement of requirements) {
      if (settled.has(requirementKey(requirement))) {
        continue;
      }

      let runs = listWorkflowRuns({
        repo,
        workflowName: requirement.workflowName,
        sha,
        useCommitFilter: true,
        ghJson: ghJsonImpl,
      });
      let run = selectRunForRequirement(runs, sha);

      if (!run) {
        runs = listWorkflowRuns({
          repo,
          workflowName: requirement.workflowName,
          sha,
          useCommitFilter: false,
          ghJson: ghJsonImpl,
        });
        run = selectRunForRequirement(runs, sha);
      }

      if (!run) {
        pending.push(`${requirement.workflowName} (no run)`);
        continue;
      }

      const details = ghJsonImpl([
        'run',
        'view',
        String(run.databaseId),
        '--repo',
        repo,
        '--json',
        'status,conclusion,headSha,jobs,url,workflowName',
      ]);
      const state = classifyRequirementState(details, requirement.jobName);

      if (state === 'success') {
        settled.add(requirementKey(requirement));
        console.log(
          `Quality watch satisfied: ${requirement.workflowName} / ${requirement.jobName} (${details.url})`
        );
        continue;
      }

      if (state === 'failure') {
        const job = details.jobs?.find((candidate) => candidate.name === requirement.jobName);
        failures.push({
          workflowName: requirement.workflowName,
          jobName: requirement.jobName,
          conclusion: job?.conclusion ?? details.conclusion ?? 'missing',
          url: details.url,
        });
        continue;
      }

      pending.push(`${requirement.workflowName} (${details.status})`);
    }

    if (failures.length > 0) {
      return { outcome: 'terminal_failure', failures };
    }
    if (settled.size === requirements.length) {
      return { outcome: 'success', failures: [] };
    }

    console.log(`Waiting for same-commit release quality: ${pending.join(', ')}`);
    await sleepImpl(pollSeconds * 1000);
  }

  return { outcome: 'timeout', failures: [] };
}

function appendReleaseGateSummary({ sha, results, error }) {
  if (!process.env.GITHUB_STEP_SUMMARY) {
    return;
  }

  const lines = ['## Release Quality Gate', '', `Commit: \`${sha}\``, ''];

  if (error) {
    lines.push(
      'Package and publish jobs are blocked because required same-commit release evidence is not green.',
      '',
      `Failure: ${error.message}`,
      ''
    );
  } else {
    lines.push('Required same-commit release evidence is green.', '');
  }

  if (results.length > 0) {
    lines.push('| Requirement | Conclusion | Run |', '| --- | --- | --- |');
    for (const result of results) {
      lines.push(
        `| ${result.workflowName} / ${result.jobName} | ${result.conclusion} | ${result.url} |`
      );
    }
    lines.push('');
  }

  appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${lines.join('\n')}\n`);
}

async function main() {
  const { mode, repo, sha, requirements, timeoutMinutes, pollSeconds } = parseArgs(
    process.argv.slice(2)
  );
  const currentRunId = String(process.env.GITHUB_RUN_ID ?? '').trim();
  const timeoutAt = Date.now() + timeoutMinutes * 60 * 1000;

  if (mode === 'watch') {
    const result = await watchRequirements({
      repo,
      sha,
      requirements,
      timeoutAt,
      pollSeconds,
    });

    if (result.outcome === 'terminal_failure') {
      for (const failure of result.failures) {
        console.error(
          `${failure.workflowName} / ${failure.jobName} concluded "${failure.conclusion}" for ${sha}: ${failure.url}`
        );
      }
      process.exitCode = 2;
      return;
    }

    if (result.outcome === 'timeout') {
      console.log(
        `Quality watch timed out after ${timeoutMinutes} minutes for ${sha}; the release job's own gate decides.`
      );
      process.exitCode = 3;
      return;
    }

    console.log(`Quality watch satisfied: all required same-commit evidence is green for ${sha}.`);
    return;
  }

  const results = [];

  try {
    for (const requirement of requirements) {
      const result = await waitForRequirement({
        repo,
        sha,
        currentRunId,
        ...requirement,
        timeoutAt,
        pollSeconds,
      });
      results.push(result);
    }
    appendReleaseGateSummary({ sha, results });
  } catch (error) {
    appendReleaseGateSummary({ sha, results, error });
    throw error;
  }
}

const isEntryPoint =
  process.argv[1] !== undefined && pathToFileURL(process.argv[1]).href === import.meta.url;

if (isEntryPoint) {
  main().catch((error) => {
    console.error(error.message);
    process.exit(1);
  });
}
