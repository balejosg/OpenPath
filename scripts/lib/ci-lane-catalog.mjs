/**
 * ci-lane-catalog.mjs - Data for the "these changed files select these CI lanes" rule.
 *
 * The rules are a transcription of the inline bash expressions that lived in the
 * "Detect changed paths" steps of .github/workflows/{e2e-tests,ci,installer-contracts}.yml.
 * Prefix and exact rules are compared as strings, never compiled into a regular
 * expression. Pattern rules are kept only where the original expression used one.
 *
 * Add a lane path here and to the lane examples; tests/ci-lane-selection.test.mjs
 * proves the examples and tests/ci-lane-trigger-coverage.test.mjs keeps the
 * workflows free of on.*.paths filters.
 */

export const CI_PATH_GROUPS = {
  // firefox-extension/(manifest\.json|package\.json|tsconfig(\.build)?\.json|src/|blocked/|popup/|icons/)
  firefoxRuntime: [
    { prefix: 'firefox-extension/manifest.json' },
    { prefix: 'firefox-extension/package.json' },
    { prefix: 'firefox-extension/tsconfig.json' },
    { prefix: 'firefox-extension/tsconfig.build.json' },
    { prefix: 'firefox-extension/src/' },
    { prefix: 'firefox-extension/blocked/' },
    { prefix: 'firefox-extension/popup/' },
    { prefix: 'firefox-extension/icons/' },
  ],

  // windows_offline_installer_pattern, shared by ci.yml and e2e-tests.yml
  windowsOfflineInstaller: [
    { pattern: /^api\/src\/lib\/windows-offline-installer[^/]*$/ },
    { exact: 'api/src/routes/windows-offline-installer.ts' },
    { pattern: /^api\/src\/services\/windows-offline-installer-[^/]+\.service\.ts$/ },
    { exact: 'api/src/server-runtime.ts' },
    { pattern: /^api\/tests\/windows-offline-installer-[^/]+\.test\.ts$/ },
    { exact: 'api/tests/server-runtime.test.ts' },
    { exact: 'scripts/windows-offline-installer-canary.mjs' },
    { exact: 'tests/windows-offline-installer-canary.test.mjs' },
    { exact: 'tests/e2e/ci/run-windows-personalized-offline-installer-e2e.ps1' },
  ],

  // Release workflows, the release gate helpers, the SSE selector and repo-config contracts.
  releaseInfrastructure: [
    { exact: '.github/workflows/installer-contracts.yml' },
    { exact: '.github/workflows/prerelease-deb.yml' },
    { exact: '.github/workflows/release-extension.yml' },
    { exact: '.github/workflows/release-scripts.yml' },
    { exact: 'scripts/require-release-quality-gate.mjs' },
    { exact: 'scripts/select-windows-student-policy-sse-group.mjs' },
    { exact: 'scripts/select-ci-lanes.mjs' },
    { exact: 'scripts/lib/ci-lane-catalog.mjs' },
    { prefix: 'tests/repo-config/' },
  ],
};

const E2E_WORKFLOW_FILES = [
  { exact: '.github/workflows/e2e-tests.yml' },
  { exact: '.github/workflows/installer-contracts.yml' },
  { exact: '.github/workflows/prerelease-deb.yml' },
  { exact: '.github/workflows/release-extension.yml' },
  { exact: '.github/workflows/release-scripts.yml' },
];

const E2E_PACKAGE_FILES = [{ exact: 'package.json' }, { exact: 'package-lock.json' }];

export const CI_LANE_CATALOG = {
  'e2e-tests': {
    releaseInfraOnly: {
      output: 'release_infra_only',
      group: 'releaseInfrastructure',
    },
    manualMatrix: {
      linux_e2e: { platforms: ['all', 'linux'], suites: ['all', 'e2e'] },
      windows_e2e: { platforms: ['all', 'windows'], suites: ['all', 'e2e'] },
      linux_student_policy: { platforms: ['all', 'linux'], suites: ['all', 'student-policy'] },
      windows_student_policy: { platforms: ['all', 'windows'], suites: ['all', 'student-policy'] },
      windows_captive_portal: { platforms: ['all', 'windows'], suites: ['all', 'captive-portal'] },
      linux_contract_scenarios: { platforms: ['all', 'linux'], suites: ['all'] },
      windows_contract_scenarios: { platforms: ['all', 'windows'], suites: ['all'] },
    },
    lanes: [
      {
        output: 'linux_e2e',
        rules: [
          { prefix: 'linux/' },
          { prefix: 'rust/' },
          { prefix: 'runtime/' },
          { group: 'firefoxRuntime' },
          { prefix: 'tests/e2e/Dockerfile' },
          { prefix: 'tests/e2e/Dockerfile.bats-runner' },
          { prefix: 'tests/e2e/agent-integration.bats' },
          { prefix: 'tests/e2e/ci/run-linux-e2e.sh' },
          { prefix: 'tests/e2e/docker-compose.e2e.yml' },
          { prefix: 'tests/e2e/docker-e2e-runner.sh' },
          { prefix: 'tests/e2e/linux-e2e-tests.sh' },
          { prefix: 'tests/e2e/pre-install-validation.sh' },
          { prefix: 'tests/e2e/validation/' },
          ...E2E_PACKAGE_FILES,
          { exact: 'scripts/require-release-quality-gate.mjs' },
          { prefix: '.github/actions/setup-node/' },
          { prefix: '.github/actions/build-workspaces/' },
          ...E2E_WORKFLOW_FILES,
        ],
        examples: {
          positive: ['linux/lib/dns.sh', 'runtime/browser-policy-spec.json'],
          negative: ['windows/lib/DNS.psm1', 'docs/INDEX.md'],
        },
      },
      {
        output: 'windows_e2e',
        rules: [
          { prefix: 'windows/' },
          { prefix: 'rust/' },
          { prefix: 'runtime/' },
          { prefix: 'tests/e2e/Windows-E2E.Tests.ps1' },
          { prefix: 'tests/e2e/ci/run-windows-e2e.ps1' },
          { exact: 'tests/e2e/ci/windows-dns-engine.ps1' },
          { prefix: 'tests/e2e/ci/report-windows-processes.ps1' },
          { prefix: 'tests/e2e/validation/' },
          ...E2E_PACKAGE_FILES,
          { exact: 'scripts/require-release-quality-gate.mjs' },
          ...E2E_WORKFLOW_FILES,
          { group: 'windowsOfflineInstaller' },
        ],
        exclude: [{ prefix: 'windows/tests/' }, { prefix: 'windows/offline-installer/tests/' }],
        examples: {
          positive: [
            'windows/lib/Firewall.psm1',
            'scripts/windows-offline-installer-canary.mjs',
            'tests/e2e/ci/windows-dns-engine.ps1',
          ],
          negative: [
            'linux/lib/dns.sh',
            'docs/INDEX.md',
            'windows/tests/Windows.ProxmoxWindowsLab.Tests.ps1',
            'api/tests/health.test.ts',
          ],
        },
      },
      {
        output: 'linux_student_policy',
        rules: [
          { prefix: 'api/' },
          { prefix: 'rust/' },
          { prefix: 'shared/' },
          { prefix: 'domain-db/' },
          { prefix: 'linux/' },
          { prefix: 'runtime/' },
          { group: 'firefoxRuntime' },
          { prefix: 'tests/e2e/Dockerfile.student' },
          { prefix: 'tests/e2e/ci/run-linux-student-flow.sh' },
          { prefix: 'tests/e2e/student-flow/' },
          { prefix: 'tests/e2e/validation/' },
          { prefix: 'tests/selenium/' },
          { exact: 'docker-compose.test.yml' },
          ...E2E_PACKAGE_FILES,
          { exact: 'scripts/require-release-quality-gate.mjs' },
          { prefix: '.github/actions/setup-node/' },
          ...E2E_WORKFLOW_FILES,
        ],
        exclude: [{ prefix: 'api/tests/' }],
        examples: {
          positive: [
            'api/src/services/request-query.service.ts',
            'tests/selenium/student-policy-flow.e2e.ts',
          ],
          negative: [
            'windows/lib/DNS.psm1',
            'docs/INDEX.md',
            'windows/tests/Windows.ProxmoxWindowsLab.Tests.ps1',
            'api/tests/health.test.ts',
          ],
        },
      },
      {
        output: 'windows_student_policy',
        rules: [
          { prefix: 'api/' },
          { prefix: 'rust/' },
          { prefix: 'shared/' },
          { prefix: 'domain-db/' },
          { prefix: 'windows/' },
          { prefix: 'runtime/' },
          { group: 'firefoxRuntime' },
          { prefix: 'tests/e2e/ci/run-windows-student-flow.ps1' },
          { exact: 'tests/e2e/ci/windows-dns-engine.ps1' },
          { exact: 'tests/e2e/ci/Invoke-OpenPathForcedUpdate.ps1' },
          { prefix: 'tests/e2e/ci/run-windows-browser-boundary-ci.ps1' },
          { prefix: 'tests/e2e/ci/DisposableWindowsTarget.psm1' },
          { prefix: 'tests/e2e/ci/BrowserBoundaryProbe.psm1' },
          { prefix: 'tests/e2e/ci/Test-InstalledBoundaryNative.ps1' },
          { prefix: 'tests/e2e/ci/run-windows-offline-installer-exe.ps1' },
          { prefix: 'tests/e2e/student-flow/' },
          { prefix: 'tests/e2e/validation/' },
          { prefix: 'tests/selenium/' },
          ...E2E_PACKAGE_FILES,
          { exact: 'scripts/require-release-quality-gate.mjs' },
          { prefix: '.github/actions/setup-node/' },
          ...E2E_WORKFLOW_FILES,
        ],
        exclude: [
          { prefix: 'windows/tests/' },
          { prefix: 'windows/offline-installer/tests/' },
          { prefix: 'api/tests/' },
        ],
        examples: {
          positive: [
            'windows/OpenPath.ps1',
            'api/src/services/request-query.service.ts',
            'tests/e2e/ci/windows-dns-engine.ps1',
            'tests/e2e/ci/Invoke-OpenPathForcedUpdate.ps1',
          ],
          negative: [
            'linux/lib/dns.sh',
            'docs/INDEX.md',
            'windows/tests/Windows.ProxmoxWindowsLab.Tests.ps1',
            'api/tests/health.test.ts',
          ],
        },
      },
      {
        output: 'windows_captive_portal',
        rules: [
          { prefix: 'windows/' },
          { prefix: 'rust/' },
          { prefix: 'firefox-extension/' },
          { exact: 'tests/e2e/ci/run-windows-captive-portal-navigation.ps1' },
          { exact: 'tests/e2e/ci/windows-direct-runtime-staging.ps1' },
          { exact: 'tests/e2e/ci/windows-dns-engine.ps1' },
          { exact: 'tests/e2e/ci/acrylic-dns-spike-helpers.ps1' },
          { exact: 'scripts/run-windows-runner-direct.mjs' },
          { exact: 'scripts/lib/windows-direct-diagnostic-modes.mjs' },
          { exact: '.github/workflows/e2e-tests.yml' },
        ],
        exclude: [{ prefix: 'windows/tests/' }, { prefix: 'windows/offline-installer/tests/' }],
        examples: {
          positive: [
            'windows/lib/DNS.psm1',
            'scripts/run-windows-runner-direct.mjs',
            'scripts/lib/windows-direct-diagnostic-modes.mjs',
          ],
          negative: [
            'api/src/routes/health.ts',
            'docs/INDEX.md',
            'windows/tests/Windows.ProxmoxWindowsLab.Tests.ps1',
            'api/tests/health.test.ts',
          ],
        },
      },
      {
        output: 'linux_contract_scenarios',
        rules: [
          { prefix: 'tests/contracts/scenarios/' },
          { prefix: 'rust/' },
          { prefix: 'tests/e2e/contract-scenarios/' },
          { exact: 'tests/contract-scenarios.bats' },
          { prefix: 'linux/lib/' },
          { exact: 'tests/e2e/Dockerfile' },
          { exact: 'tests/e2e/docker-e2e-runner.sh' },
          { exact: 'tests/e2e/ci/run-linux-e2e.sh' },
          { exact: 'tests/e2e/ci/run-linux-contract-scenarios.sh' },
          { exact: '.github/workflows/e2e-tests.yml' },
        ],
        examples: {
          positive: ['tests/contracts/scenarios/dns.bats', 'linux/lib/privacy.sh'],
          negative: ['windows/lib/DNS.psm1', 'docs/INDEX.md'],
        },
      },
      {
        output: 'windows_contract_scenarios',
        rules: [
          { prefix: 'tests/contracts/scenarios/' },
          { prefix: 'rust/' },
          { prefix: 'tests/e2e/contract-scenarios/' },
          { exact: 'tests/e2e/ci/run-windows-contract-scenarios.ps1' },
          { exact: 'tests/e2e/Windows-ContractScenarios.Tests.ps1' },
          { exact: 'tests/e2e/ci/windows-direct-runtime-staging.ps1' },
          { exact: 'tests/e2e/ci/windows-dns-engine.ps1' },
          { exact: 'windows/lib/Firewall.psm1' },
          { prefix: 'windows/lib/internal/Firewall.' },
          { exact: 'windows/lib/DNS.psm1' },
          { prefix: 'windows/lib/internal/DNS.' },
          { prefix: 'windows/lib/internal/AgentService.' },
          { prefix: 'windows/lib/internal/Acrylic' },
          { exact: '.github/workflows/e2e-tests.yml' },
        ],
        examples: {
          positive: [
            'tests/e2e/ci/run-windows-contract-scenarios.ps1',
            'windows/lib/internal/Firewall.Core.psm1',
          ],
          negative: ['linux/lib/dns.sh', 'docs/INDEX.md'],
        },
      },
    ],
  },

  ci: {
    lanes: [
      {
        output: 'linux_bound',
        rules: [
          { prefix: 'linux/' },
          { prefix: 'rust/' },
          { pattern: /^tests\/[^/]+\.bats$/ },
          { exact: 'tests/e2e/agent-integration.bats' },
          { pattern: /^tests\/e2e\/ci\/run-linux-[^/]+\.sh/ },
          { prefix: 'tests/e2e/Dockerfile' },
          { exact: '.github/workflows/ci.yml' },
          { exact: 'scripts/require-release-quality-gate.mjs' },
          { exact: '.github/workflows/e2e-tests.yml' },
          { exact: '.github/workflows/installer-contracts.yml' },
          { exact: '.github/workflows/prerelease-deb.yml' },
          { exact: '.github/workflows/release-extension.yml' },
          { exact: '.github/workflows/release-scripts.yml' },
        ],
        examples: {
          positive: ['linux/lib/dns.sh', 'tests/dns.bats', 'tests/e2e/ci/run-linux-e2e.sh'],
          negative: ['windows/lib/DNS.psm1', 'docs/INDEX.md'],
        },
      },
      {
        output: 'windows_bound',
        rules: [
          { prefix: 'windows/' },
          { prefix: 'rust/' },
          { prefix: 'tests/e2e/Windows-E2E.Tests.ps1' },
          { prefix: 'tests/e2e/ci/run-windows-pester-isolated.ps1' },
          { prefix: 'tests/e2e/ci/WindowsPesterShardPlan.psm1' },
          { prefix: 'tests/e2e/ci/DisposableWindowsTarget.psm1' },
          { pattern: /^tests\/e2e\/ci\/run-windows-[^/]+\.ps1/ },
          { prefix: 'tests/e2e/ci/acrylic-dns-spike-helpers.ps1' },
          { exact: 'tests/e2e/ci/test-openpathd-windows.ps1' },
          { exact: 'tests/e2e/ci/windows-dns-engine.ps1' },
          { prefix: 'tests/e2e/ci/desktop-survival/' },
          { pattern: /^tests\/windows-(desktop-survival|policy-converter-contrast)-/ },
          {
            pattern:
              /^scripts\/(lib\/windows-desktop-survival-evidence|validate-windows-(desktop-survival|policy-converter-contrast)-evidence)\.mjs/,
          },
          { exact: '.github/workflows/ci.yml' },
          { exact: '.github/workflows/windows-runner-pester.yml' },
          { group: 'windowsOfflineInstaller' },
          { exact: 'scripts/require-release-quality-gate.mjs' },
          { exact: '.github/workflows/e2e-tests.yml' },
          { exact: '.github/workflows/installer-contracts.yml' },
          { exact: '.github/workflows/prerelease-deb.yml' },
          { exact: '.github/workflows/release-extension.yml' },
          { exact: '.github/workflows/release-scripts.yml' },
        ],
        examples: {
          positive: [
            'windows/lib/DNS.psm1',
            'scripts/lib/windows-desktop-survival-evidence.mjs',
            'scripts/validate-windows-desktop-survival-evidence.mjs',
            'scripts/validate-windows-policy-converter-contrast-evidence.mjs',
          ],
          negative: ['linux/lib/dns.sh', 'docs/INDEX.md'],
        },
      },
      {
        output: 'rust_bound',
        rules: [
          { prefix: 'rust/' },
          { exact: '.github/workflows/ci.yml' },
          { exact: 'scripts/require-release-quality-gate.mjs' },
          { exact: '.github/workflows/e2e-tests.yml' },
          { exact: '.github/workflows/installer-contracts.yml' },
          { exact: '.github/workflows/prerelease-deb.yml' },
          { exact: '.github/workflows/release-extension.yml' },
          { exact: '.github/workflows/release-scripts.yml' },
        ],
        examples: {
          positive: ['rust/crates/openpath-core/src/lib.rs', 'rust/Cargo.toml'],
          negative: ['linux/lib/dns.sh', 'docs/INDEX.md'],
        },
      },
      {
        output: 'virtualbox_bound',
        rules: [
          { exact: 'windows/lib/internal/Network.BridgeFilters.ps1' },
          { exact: 'windows/lib/internal/Network.VmInternet.ps1' },
          { exact: 'windows/lib/internal/SessionProcess.ps1' },
          { exact: 'windows/lib/Network.psm1' },
          { exact: 'tests/e2e/ci/test-windows-virtualbox-bridge.ps1' },
          { exact: '.github/workflows/ci.yml' },
        ],
        examples: {
          positive: [
            'windows/lib/internal/Network.BridgeFilters.ps1',
            'windows/lib/internal/Network.VmInternet.ps1',
            'windows/lib/internal/SessionProcess.ps1',
            'tests/e2e/ci/test-windows-virtualbox-bridge.ps1',
          ],
          // The real-VirtualBox script does not run the Pester suite.
          negative: ['windows/tests/Windows.Network.Tests.ps1', 'docs/INDEX.md'],
        },
      },
      {
        output: 'delivery_contracts',
        rules: [
          { prefix: 'api/' },
          { prefix: 'rust/' },
          { prefix: 'domain-db/' },
          { prefix: 'shared/' },
          { prefix: 'firefox-extension/' },
          { prefix: 'windows/' },
          { prefix: 'tests/' },
          // Panel side of the VM Internet control.
          { prefix: 'react-spa/src/components/classrooms/' },
          { prefix: 'react-spa/src/views/Classrooms.tsx' },
          { prefix: 'react-spa/src/i18n/' },
          { exact: 'react-spa/package.json' },
          { exact: 'scripts/require-release-quality-gate.mjs' },
          { exact: '.github/workflows/ci.yml' },
          { exact: '.github/workflows/e2e-tests.yml' },
          { exact: '.github/workflows/installer-contracts.yml' },
          { exact: '.github/workflows/prerelease-deb.yml' },
          { exact: '.github/workflows/release-extension.yml' },
          { exact: '.github/workflows/release-scripts.yml' },
        ],
        examples: {
          positive: [
            'api/src/routes/health.ts',
            'shared/src/vm-internet.ts',
            'react-spa/src/components/classrooms/ClassroomVmInternetCard.tsx',
            'tests/e2e/Windows-E2E.Tests.ps1',
          ],
          negative: ['linux/lib/dns.sh', 'docs/INDEX.md', 'react-spa/src/views/Groups.tsx'],
        },
      },
    ],
  },

  'installer-contracts': {
    lanes: [
      {
        output: 'installer_contracts',
        rules: [
          { prefix: 'VERSION' },
          { prefix: 'rust/' },
          { prefix: 'package.json' },
          { prefix: 'package-lock.json' },
          { prefix: 'linux/' },
          { prefix: 'firefox-extension/' },
          { prefix: 'tests/e2e/' },
          { prefix: 'tests/install.bats' },
          { exact: 'scripts/require-release-quality-gate.mjs' },
          { exact: '.github/workflows/installer-contracts.yml' },
          { exact: '.github/workflows/release-scripts.yml' },
          { exact: '.github/workflows/release-extension.yml' },
          { exact: '.github/workflows/prerelease-deb.yml' },
          { exact: '.github/workflows/e2e-tests.yml' },
        ],
        examples: {
          positive: ['VERSION', 'linux/install.sh'],
          negative: ['windows/OpenPath.ps1', 'api/src/routes/health.ts'],
        },
      },
    ],
  },
};
