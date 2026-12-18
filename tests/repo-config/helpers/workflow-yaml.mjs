/**
 * Structured YAML helpers for GitHub Actions workflow and composite action
 * contract tests.
 *
 * Encapsulates YAML 1.2 parsing via `yaml` so contract suites inspect parsed
 * workflow objects (immune to YAML comments and formatting differences) and
 * verify step ordering by real `steps[]` index rather than raw text offsets.
 */
import assert from 'node:assert/strict';
import { parse as parseYaml } from 'yaml';
import { readText } from '../support.mjs';

/**
 * Parse a GitHub Actions workflow or composite action YAML string.
 * @param {string} yamlText
 * @param {string} [label='workflow YAML']
 * @returns {Record<string, any>}
 */
export function parseWorkflowYaml(yamlText, label = 'workflow YAML') {
  const parsed = parseYaml(yamlText);
  assert.ok(
    parsed && typeof parsed === 'object' && !Array.isArray(parsed),
    `${label} should parse to a YAML mapping`
  );
  return parsed;
}

/**
 * Read and parse a workflow YAML file relative to the repository root.
 * @param {string} relativePath
 * @returns {Record<string, any>}
 */
export function readWorkflow(relativePath) {
  return parseWorkflowYaml(readText(relativePath), relativePath);
}

/**
 * Read and parse a composite action YAML file relative to the repository root.
 * @param {string} relativePath
 * @returns {Record<string, any>}
 */
export function readAction(relativePath) {
  return parseWorkflowYaml(readText(relativePath), relativePath);
}

/**
 * Read and parse any non-workflow YAML file (for example docker-compose.yml)
 * relative to the repository root.
 * @param {string} relativePath
 * @returns {Record<string, any>}
 */
export function readYamlFile(relativePath) {
  return parseWorkflowYaml(readText(relativePath), relativePath);
}

/**
 * Normalize a workflow `on` trigger declaration into a plain object keyed by
 * event name.
 * @param {Record<string, any>} workflow
 * @returns {Record<string, any>}
 */
export function getTriggers(workflow) {
  const raw = workflow?.on;
  if (typeof raw === 'string') {
    return { [raw]: null };
  }
  if (Array.isArray(raw)) {
    return Object.fromEntries(raw.map((eventName) => [String(eventName), null]));
  }
  if (raw && typeof raw === 'object') {
    return raw;
  }
  return {};
}

/**
 * Check whether a workflow declares a given trigger event.
 * Uses `Object.hasOwn` because empty `workflow_dispatch:` parses to `null`.
 * @param {Record<string, any>} workflow
 * @param {string} eventName
 * @returns {boolean}
 */
export function hasTrigger(workflow, eventName) {
  return Object.hasOwn(getTriggers(workflow), eventName);
}

/**
 * Normalize a `branches` field into a string array.
 * @param {unknown} value
 * @returns {string[]}
 */
function normalizeStringList(value) {
  if (typeof value === 'string') {
    return [value];
  }
  if (Array.isArray(value)) {
    return value.map((item) => String(item));
  }
  return [];
}

/**
 * Assert that a workflow pushes on `main` without `paths` or `paths-ignore`.
 * @param {Record<string, any>} workflow
 * @param {string} workflowFile
 * @param {string} message
 */
export function assertMainPushWithoutPathFilter(workflow, workflowFile, message) {
  assert.ok(hasTrigger(workflow, 'push'), `${workflowFile} should declare an on.push trigger`);
  const pushTrigger = getTriggers(workflow).push;
  assert.ok(
    pushTrigger && typeof pushTrigger === 'object',
    `${workflowFile} should configure on.push as a mapping`
  );
  assert.deepEqual(
    normalizeStringList(pushTrigger.branches),
    ['main'],
    `${workflowFile} should push on main`
  );
  assert.ok(
    !Object.hasOwn(pushTrigger, 'paths') && !Object.hasOwn(pushTrigger, 'paths-ignore'),
    message
  );
}

/**
 * Assert that a workflow's branch-targeted triggers target `main` and never `master`.
 * @param {Record<string, any>} workflow
 * @param {string} workflowFile
 */
export function assertTargetsMainOnly(workflow, workflowFile) {
  const triggers = getTriggers(workflow);
  let sawMainBranch = false;

  for (const eventName of ['push', 'pull_request', 'pull_request_target']) {
    if (!Object.hasOwn(triggers, eventName)) {
      continue;
    }
    const config = triggers[eventName];
    if (!config || typeof config !== 'object' || !Object.hasOwn(config, 'branches')) {
      continue;
    }
    const branches = normalizeStringList(config.branches);
    if (branches.includes('main')) {
      sawMainBranch = true;
    }
    assert.ok(!branches.includes('master'), `${workflowFile} should not target master`);
  }

  assert.ok(sawMainBranch, `${workflowFile} should target main`);
}

/**
 * Assert that none of the forbidden trigger events are declared on a workflow.
 * @param {Record<string, any>} workflow
 * @param {string[]} forbiddenEvents
 * @param {string} message
 */
export function assertNoTriggers(workflow, forbiddenEvents, message) {
  for (const eventName of forbiddenEvents) {
    assert.ok(!hasTrigger(workflow, eventName), message);
  }
}

/**
 * Return a named job from a parsed workflow, failing if it is missing.
 * @param {Record<string, any>} workflow
 * @param {string} jobId
 * @param {string} [label='workflow']
 * @returns {Record<string, any>}
 */
export function getJob(workflow, jobId, label = 'workflow') {
  const job = workflow?.jobs?.[jobId];
  assert.ok(job && typeof job === 'object', `${label} should define a ${jobId} job`);
  return job;
}

/**
 * Return `[jobId, job]` entries for a parsed workflow.
 * @param {Record<string, any>} workflow
 * @returns {Array<[string, Record<string, any>]>}
 */
export function getJobEntries(workflow) {
  if (!workflow?.jobs || typeof workflow.jobs !== 'object') {
    return [];
  }
  return Object.entries(workflow.jobs);
}

/**
 * Normalize a job's `needs` field into a string array.
 * @param {Record<string, any>} job
 * @returns {string[]}
 */
export function getJobNeeds(job) {
  return normalizeStringList(job?.needs);
}

/**
 * Normalize a job's `runs-on` field into a string array.
 * @param {Record<string, any>} job
 * @returns {string[]}
 */
export function getRunsOn(job) {
  return normalizeStringList(job?.['runs-on']);
}

/**
 * Return the `steps` array from a job, composite action, or steps array.
 * @param {Record<string, any> | Array<Record<string, any>>} jobOrAction
 * @returns {Array<Record<string, any>>}
 */
export function getSteps(jobOrAction) {
  if (Array.isArray(jobOrAction)) {
    return jobOrAction;
  }
  if (Array.isArray(jobOrAction?.steps)) {
    return jobOrAction.steps;
  }
  if (Array.isArray(jobOrAction?.runs?.steps)) {
    return jobOrAction.runs.steps;
  }
  return [];
}

/**
 * Return all steps across a workflow (all jobs), a single job, or a composite action.
 * @param {Record<string, any> | Array<Record<string, any>>} workflowOrAction
 * @returns {Array<Record<string, any>>}
 */
export function getAllSteps(workflowOrAction) {
  if (Array.isArray(workflowOrAction)) {
    return workflowOrAction;
  }
  if (Array.isArray(workflowOrAction?.steps)) {
    return workflowOrAction.steps;
  }
  if (Array.isArray(workflowOrAction?.runs?.steps)) {
    return workflowOrAction.runs.steps;
  }
  if (workflowOrAction?.jobs && typeof workflowOrAction.jobs === 'object') {
    return getJobEntries(workflowOrAction).flatMap(([, job]) => getSteps(job));
  }
  return [];
}

/**
 * Collect all `uses` references from steps and reusable workflow job calls.
 * @param {Record<string, any>} workflowOrAction
 * @returns {string[]}
 */
export function getUsedActions(workflowOrAction) {
  const used = [];
  for (const [, job] of getJobEntries(workflowOrAction)) {
    if (typeof job?.uses === 'string') {
      used.push(job.uses);
    }
  }
  for (const step of getAllSteps(workflowOrAction)) {
    if (typeof step?.uses === 'string') {
      used.push(step.uses);
    }
  }
  return used;
}

/**
 * Convert a step name string or predicate into a step predicate.
 * @param {string | ((step: Record<string, any>, index: number) => boolean)} matcher
 * @returns {(step: Record<string, any>, index: number) => boolean}
 */
function toStepPredicate(matcher) {
  if (typeof matcher === 'function') {
    return matcher;
  }
  return (step) => step?.name === matcher;
}

/**
 * Find the 0-based index of the first matching step in a job, action, or steps array.
 * @param {Record<string, any> | Array<Record<string, any>>} jobOrSteps
 * @param {string | ((step: Record<string, any>, index: number) => boolean)} matcher
 * @returns {number}
 */
export function findStepIndex(jobOrSteps, matcher) {
  const steps = getSteps(jobOrSteps);
  const predicate = toStepPredicate(matcher);
  return steps.findIndex((step, index) => Boolean(predicate(step, index)));
}

/**
 * Find the first matching step in a job, action, or steps array.
 * @param {Record<string, any> | Array<Record<string, any>>} jobOrSteps
 * @param {string | ((step: Record<string, any>, index: number) => boolean)} matcher
 * @returns {Record<string, any> | undefined}
 */
export function findStep(jobOrSteps, matcher) {
  const steps = getSteps(jobOrSteps);
  const index = findStepIndex(steps, matcher);
  return index >= 0 ? steps[index] : undefined;
}

/**
 * Require a matching step in a job, action, or steps array and return it.
 * @param {Record<string, any> | Array<Record<string, any>>} jobOrSteps
 * @param {string | ((step: Record<string, any>, index: number) => boolean)} matcher
 * @param {string} [message]
 * @returns {Record<string, any>}
 */
export function requireStep(jobOrSteps, matcher, message) {
  const step = findStep(jobOrSteps, matcher);
  assert.ok(
    step,
    message ??
      `expected step matching ${typeof matcher === 'string' ? JSON.stringify(matcher) : 'predicate'}`
  );
  return step;
}

/**
 * Assert that the first matching step appears strictly before the second matching step
 * by real index in `steps[]`.
 * @param {Record<string, any> | Array<Record<string, any>>} jobOrSteps
 * @param {string | ((step: Record<string, any>, index: number) => boolean)} firstMatcher
 * @param {string | ((step: Record<string, any>, index: number) => boolean)} secondMatcher
 * @param {string} message
 */
export function assertStepOrder(jobOrSteps, firstMatcher, secondMatcher, message) {
  const steps = getSteps(jobOrSteps);
  const firstIndex = findStepIndex(steps, firstMatcher);
  const secondIndex = findStepIndex(steps, secondMatcher);

  assert.ok(
    firstIndex >= 0 && secondIndex >= 0 && firstIndex < secondIndex,
    message ??
      `expected first step (index ${firstIndex}) to precede second step (index ${secondIndex})`
  );
}

/**
 * Recursively collect all scalar values (strings, numbers, booleans) from a
 * parsed YAML node together with their dotted path.
 * @param {unknown} node
 * @param {string} [basePath='']
 * @returns {Array<{ path: string, value: string }>}
 */
export function collectYamlScalars(node, basePath = '') {
  if (node === null || node === undefined) {
    return [];
  }
  if (typeof node === 'string' || typeof node === 'number' || typeof node === 'boolean') {
    return [{ path: basePath || '$', value: String(node) }];
  }
  if (Array.isArray(node)) {
    return node.flatMap((item, index) => collectYamlScalars(item, `${basePath}[${index}]`));
  }
  if (typeof node === 'object') {
    return Object.entries(node).flatMap(([key, value]) =>
      collectYamlScalars(value, basePath ? `${basePath}.${key}` : key)
    );
  }
  return [];
}

/**
 * Test whether a string matches a string needle or RegExp.
 * @param {string} text
 * @param {string | RegExp} needleOrRegex
 * @returns {boolean}
 */
function matchesNeedle(text, needleOrRegex) {
  if (needleOrRegex instanceof RegExp) {
    return needleOrRegex.test(text);
  }
  return text.includes(needleOrRegex);
}

/**
 * Assert that no real scalar value anywhere in a parsed YAML node matches a
 * forbidden string or RegExp (immune to YAML `#` comments).
 * @param {unknown} node
 * @param {string | RegExp} needleOrRegex
 * @param {string} message
 */
export function assertNoYamlValueMatches(node, needleOrRegex, message) {
  for (const { path, value } of collectYamlScalars(node)) {
    assert.ok(!matchesNeedle(value, needleOrRegex), `${message} (matched at ${path})`);
  }
}

/**
 * Return all `step.run` strings from a job, workflow, or composite action.
 * @param {Record<string, any> | Array<Record<string, any>>} jobOrWorkflow
 * @returns {string[]}
 */
export function getStepRuns(jobOrWorkflow) {
  return getAllSteps(jobOrWorkflow)
    .map((step) => step?.run)
    .filter((run) => typeof run === 'string');
}

/**
 * Assert that at least one `step.run` script includes a needle or matches a RegExp.
 * @param {Record<string, any> | Array<Record<string, any>>} jobOrWorkflow
 * @param {string | RegExp} needleOrRegex
 * @param {string} message
 */
export function assertAnyStepRunIncludes(jobOrWorkflow, needleOrRegex, message) {
  const runs = getStepRuns(jobOrWorkflow);
  assert.ok(
    runs.some((run) => matchesNeedle(run, needleOrRegex)),
    message
  );
}

/**
 * Assert that no `step.run` script includes a needle or matches a RegExp.
 * @param {Record<string, any> | Array<Record<string, any>>} jobOrWorkflow
 * @param {string | RegExp} needleOrRegex
 * @param {string} message
 */
export function assertNoStepRunMatches(jobOrWorkflow, needleOrRegex, message) {
  for (const run of getStepRuns(jobOrWorkflow)) {
    assert.ok(!matchesNeedle(run, needleOrRegex), message);
  }
}

/**
 * Check whether an env key is declared at workflow, job, or step level.
 * @param {Record<string, any>} node
 * @param {string} key
 * @returns {boolean}
 */
export function hasEnvKey(node, key) {
  if (node?.env && typeof node.env === 'object' && Object.hasOwn(node.env, key)) {
    return true;
  }
  for (const [, job] of getJobEntries(node)) {
    if (job?.env && typeof job.env === 'object' && Object.hasOwn(job.env, key)) {
      return true;
    }
  }
  for (const step of getAllSteps(node)) {
    if (step?.env && typeof step.env === 'object' && Object.hasOwn(step.env, key)) {
      return true;
    }
  }
  return false;
}
