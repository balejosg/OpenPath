import { StudentPolicyServerClient } from './student-policy-client';
import { runEmbeddedOnlyNavigationScenarios } from './embedded-only-navigation-scenarios';
import { StudentPolicyDriver } from './student-policy-driver';
import {
  getDiagnosticsDir,
  getPolicyMode,
  getStudentPolicyCoverageProfile,
  getStudentPolicyScenarioGroup,
  loadScenarioFromEnv,
  optionalEnv,
} from './student-policy-env';
import {
  runExemptionAndScheduleScenarios,
  runFallbackPropagationProbe,
  runDnsEvidenceMatrixScenario,
  runDnsEvidenceMatrixV2Scenario,
  runBrowserDependencyObservabilitySpikeScenario,
  runDnsDiscoverySpikeScenario,
  runLinuxRuntimeDependencyApplyScenario,
  runPathBlockingScenarios,
  runRequestLifecycleScenarios,
  runStudentPolicyMatrix,
  runStudentPolicyMatrixPhaseTwo,
  writeStudentPolicyScenarioTimings,
} from './student-policy-scenarios';
import type {
  PolicyMode,
  RunResult,
  StudentPolicyCoverageProfile,
  StudentPolicyDriverOptions,
  StudentPolicyScenarioGroup,
} from './student-policy-types';

type StudentPolicySuite =
  | 'matrix'
  | 'matrix-phase-two'
  | 'fallback-propagation'
  | 'dns-discovery-spike'
  | 'dns-evidence-matrix'
  | 'dns-evidence-matrix-v2'
  | 'browser-dependency-observability-spike'
  | 'linux-runtime-dependency-apply'
  | 'linux-embedded-only-navigation'
  | 'request-lifecycle'
  | 'path-blocking'
  | 'exemptions';

interface StudentPolicyPhasePlan {
  name: string;
  suite: StudentPolicySuite;
  useBrowser: boolean;
}

export function getStudentPolicyPhasePlan(
  mode: PolicyMode,
  coverageProfile: StudentPolicyCoverageProfile,
  scenarioGroup: StudentPolicyScenarioGroup = 'full'
): StudentPolicyPhasePlan[] {
  if (coverageProfile === 'fallback-propagation') {
    if (mode !== 'fallback') {
      throw new Error('The fallback-propagation coverage profile requires fallback mode');
    }

    return [{ name: 'fallback-propagation', suite: 'fallback-propagation', useBrowser: true }];
  }

  if (coverageProfile === 'dns-discovery-spike') {
    if (mode !== 'sse') {
      throw new Error('The dns-discovery-spike coverage profile requires sse mode');
    }

    return [{ name: 'dns-discovery-spike', suite: 'dns-discovery-spike', useBrowser: true }];
  }

  if (coverageProfile === 'dns-evidence-matrix') {
    if (mode !== 'sse') {
      throw new Error('The dns-evidence-matrix coverage profile requires sse mode');
    }

    return [{ name: 'dns-evidence-matrix', suite: 'dns-evidence-matrix', useBrowser: true }];
  }

  if (coverageProfile === 'dns-evidence-matrix-v2') {
    if (mode !== 'sse') {
      throw new Error('The dns-evidence-matrix-v2 coverage profile requires sse mode');
    }

    return [{ name: 'dns-evidence-matrix-v2', suite: 'dns-evidence-matrix-v2', useBrowser: true }];
  }

  if (coverageProfile === 'browser-dependency-observability-spike') {
    if (mode !== 'sse') {
      throw new Error(
        'The browser-dependency-observability-spike coverage profile requires sse mode'
      );
    }

    return [
      {
        name: 'browser-dependency-observability-spike',
        suite: 'browser-dependency-observability-spike',
        useBrowser: true,
      },
    ];
  }

  if (coverageProfile === 'linux-runtime-dependency-apply') {
    if (mode !== 'sse') {
      throw new Error('The linux-runtime-dependency-apply coverage profile requires sse mode');
    }

    return [
      {
        name: 'linux-runtime-dependency-apply',
        suite: 'linux-runtime-dependency-apply',
        useBrowser: true,
      },
      {
        // The scenario owns its Firefox session: it needs its own preferences.
        name: 'linux-embedded-only-navigation',
        suite: 'linux-embedded-only-navigation',
        useBrowser: false,
      },
    ];
  }

  if (scenarioGroup !== 'full') {
    return [
      { name: scenarioGroup, suite: scenarioGroup, useBrowser: scenarioGroup !== 'exemptions' },
    ];
  }

  return [
    { name: 'phase-one', suite: 'matrix', useBrowser: true },
    { name: 'phase-two', suite: 'matrix-phase-two', useBrowser: false },
  ];
}

export async function runStudentPolicySuite(
  options: StudentPolicyDriverOptions = {}
): Promise<RunResult> {
  const scenario = await loadScenarioFromEnv();
  const client = new StudentPolicyServerClient(scenario);
  const mode = getPolicyMode();
  const coverageProfile = getStudentPolicyCoverageProfile();
  const scenarioGroup = getStudentPolicyScenarioGroup();
  const diagnosticsDir =
    options.diagnosticsDir ??
    optionalEnv('OPENPATH_STUDENT_DIAGNOSTICS_DIR') ??
    getDiagnosticsDir();

  const runPhase = async (
    phaseName: string,
    runner: (driver: StudentPolicyDriver) => Promise<void>,
    phaseOptions: { useBrowser?: boolean } = {}
  ): Promise<void> => {
    const driver = new StudentPolicyDriver(scenario, {
      ...options,
      diagnosticsDir,
    });

    try {
      if (phaseOptions.useBrowser !== false) {
        await driver.setup();
      }
      if (mode === 'fallback') {
        await driver.withSseDisabled(async () => {
          await runner(driver);
        });
      } else {
        await runner(driver);
      }
    } catch (error) {
      try {
        await driver.saveDiagnostics(`student-policy-${phaseName}-failure`);
      } catch {
        // Best effort diagnostics.
      }
      throw error;
    } finally {
      await driver.teardown();
    }
  };

  try {
    for (const phase of getStudentPolicyPhasePlan(mode, coverageProfile, scenarioGroup)) {
      await runPhase(
        phase.name,
        async (driver) => {
          if (phase.suite === 'matrix') {
            await runStudentPolicyMatrix(client, driver, mode);
            return;
          }

          if (phase.suite === 'matrix-phase-two') {
            await runStudentPolicyMatrixPhaseTwo(client, driver, mode);
            return;
          }

          if (phase.suite === 'fallback-propagation') {
            await runFallbackPropagationProbe(client, driver, mode);
            return;
          }

          if (phase.suite === 'dns-discovery-spike') {
            await runDnsDiscoverySpikeScenario(client, driver, mode);
            return;
          }

          if (phase.suite === 'dns-evidence-matrix') {
            await runDnsEvidenceMatrixScenario(client, driver, mode);
            return;
          }

          if (phase.suite === 'dns-evidence-matrix-v2') {
            await runDnsEvidenceMatrixV2Scenario(client, driver, mode);
            return;
          }

          if (phase.suite === 'browser-dependency-observability-spike') {
            await runBrowserDependencyObservabilitySpikeScenario(client, driver, mode);
            return;
          }

          if (phase.suite === 'linux-runtime-dependency-apply') {
            await runLinuxRuntimeDependencyApplyScenario(client, driver, mode);
            return;
          }

          if (phase.suite === 'linux-embedded-only-navigation') {
            await runEmbeddedOnlyNavigationScenarios(client, driver.scenario, diagnosticsDir);
            return;
          }

          if (phase.suite === 'request-lifecycle') {
            await runRequestLifecycleScenarios(client, driver, mode);
            return;
          }

          if (phase.suite === 'path-blocking') {
            await runPathBlockingScenarios(client, driver, mode);
            return;
          }

          await runExemptionAndScheduleScenarios(client, driver, mode);
        },
        { useBrowser: phase.useBrowser }
      );
    }
  } finally {
    writeStudentPolicyScenarioTimings(diagnosticsDir, mode);
  }

  return { success: true, diagnosticsDir };
}
