#!/usr/bin/env bash
# Frozen oracle for the "Detect changed paths" run block of .github/workflows/e2e-tests.yml.
# It is a verbatim copy of that block with only the GitHub expressions below
# replaced by shell variables. Do not edit the body by hand:
# tests/ci-lane-selection-equivalence.test.mjs reverses the mapping and asserts
# that the body still equals the workflow text.
#
# Expression mapping:
#   $EVENT_NAME  <-  ${{ github.event_name }}
#   $MANUAL_PLATFORM  <-  ${{ github.event.inputs.platform || 'windows' }}
#   $MANUAL_SUITE  <-  ${{ github.event.inputs.suite || 'student-policy' }}
#   $MANUAL_SSE_GROUP  <-  ${{ github.event.inputs.student_policy_sse_group || 'auto' }}
#   $PR_BASE_SHA  <-  ${{ github.event.pull_request.base.sha }}
#   $PR_HEAD_SHA  <-  ${{ github.event.pull_request.head.sha }}
#   $HEAD_SHA  <-  ${{ github.sha }}
# Task 3 extended the release-infrastructure alternation with the lane selector
# and its catalog; the guard test was removed together with the workflow shell.
# --- oracle body ---
set -euo pipefail

if [ "$EVENT_NAME" = "workflow_dispatch" ]; then
  manual_platform="$MANUAL_PLATFORM"
  manual_suite="$MANUAL_SUITE"
  manual_sse_group="$MANUAL_SSE_GROUP"
  linux_e2e=false
  windows_e2e=false
  linux_student_policy=false
  windows_student_policy=false
  windows_captive_portal=false
  windows_student_policy_sse_group="$(node scripts/select-windows-student-policy-sse-group.mjs --override "$manual_sse_group")"
  windows_student_policy_sse_reason="$(node scripts/select-windows-student-policy-sse-group.mjs --override "$manual_sse_group" --reason)"

  if { [ "$manual_platform" = "all" ] || [ "$manual_platform" = "linux" ]; } &&
     { [ "$manual_suite" = "all" ] || [ "$manual_suite" = "e2e" ]; }; then
    linux_e2e=true
  fi
  if { [ "$manual_platform" = "all" ] || [ "$manual_platform" = "windows" ]; } &&
     { [ "$manual_suite" = "all" ] || [ "$manual_suite" = "e2e" ]; }; then
    windows_e2e=true
  fi
  if { [ "$manual_platform" = "all" ] || [ "$manual_platform" = "linux" ]; } &&
     { [ "$manual_suite" = "all" ] || [ "$manual_suite" = "student-policy" ]; }; then
    linux_student_policy=true
  fi
  if { [ "$manual_platform" = "all" ] || [ "$manual_platform" = "windows" ]; } &&
     { [ "$manual_suite" = "all" ] || [ "$manual_suite" = "student-policy" ]; }; then
    windows_student_policy=true
  fi
  if { [ "$manual_platform" = "all" ] || [ "$manual_platform" = "windows" ]; } &&
     { [ "$manual_suite" = "all" ] || [ "$manual_suite" = "captive-portal" ]; }; then
    windows_captive_portal=true
  fi

  linux_contract_scenarios=false
  windows_contract_scenarios=false
  if { [ "$manual_platform" = "all" ] || [ "$manual_platform" = "linux" ]; } &&
     [ "$manual_suite" = "all" ]; then
    linux_contract_scenarios=true
  fi
  if { [ "$manual_platform" = "all" ] || [ "$manual_platform" = "windows" ]; } &&
     [ "$manual_suite" = "all" ]; then
    windows_contract_scenarios=true
  fi

  echo "release_infra_only=false" >> "$GITHUB_OUTPUT"
  echo "linux_e2e=$linux_e2e" >> "$GITHUB_OUTPUT"
  echo "windows_e2e=$windows_e2e" >> "$GITHUB_OUTPUT"
  echo "linux_student_policy=$linux_student_policy" >> "$GITHUB_OUTPUT"
  echo "windows_student_policy=$windows_student_policy" >> "$GITHUB_OUTPUT"
  echo "windows_captive_portal=$windows_captive_portal" >> "$GITHUB_OUTPUT"
  echo "linux_contract_scenarios=$linux_contract_scenarios" >> "$GITHUB_OUTPUT"
  echo "windows_contract_scenarios=$windows_contract_scenarios" >> "$GITHUB_OUTPUT"
  echo "windows_student_policy_sse_group=$windows_student_policy_sse_group" >> "$GITHUB_OUTPUT"
  echo "windows_student_policy_sse_reason=$windows_student_policy_sse_reason" >> "$GITHUB_OUTPUT"
  {
    echo "### E2E Route Selection"
    echo ""
    echo "- Release infrastructure only: false"
    echo "- Windows Student Policy selected: $windows_student_policy"
    echo "- Windows Captive Portal selected: $windows_captive_portal"
    echo "- Windows Student Policy SSE group: $windows_student_policy_sse_group"
    echo "- Windows Student Policy SSE routing reason: $windows_student_policy_sse_reason"
  } >> "$GITHUB_STEP_SUMMARY"
  exit 0
fi

if [ "$EVENT_NAME" = "pull_request" ]; then
  base_sha="$PR_BASE_SHA"
  head_sha="$PR_HEAD_SHA"
  diff_base_reason="pull_request base"
else
  base_sha="${PUSH_DIFF_BASE_SHA:-}"
  head_sha="$HEAD_SHA"
  diff_base_reason="${PUSH_DIFF_BASE_REASON:-push diff base was not resolved}"
fi

select_all_lanes=false
changed_files=""
if [ -z "$base_sha" ]; then
  select_all_lanes=true
else
  changed_files="$(git diff --name-only "$base_sha" "$head_sha" || true)"
  if [ -z "$changed_files" ]; then
    changed_files="$(git show --pretty='' --name-only "$head_sha")"
  fi
fi

echo "Changed files:"
if [ -n "$changed_files" ]; then
  echo "$changed_files"
elif [ "$select_all_lanes" = "true" ]; then
  echo "(all E2E lanes selected because the push diff base is unavailable)"
else
  echo "(none)"
fi

linux_e2e=false
windows_e2e=false
linux_student_policy=false
windows_student_policy=false
windows_captive_portal=false
linux_contract_scenarios=false
windows_contract_scenarios=false
windows_student_policy_sse_group=full
windows_student_policy_sse_reason="Windows Student Policy not selected; target-platform lane not required for this diff."
release_infra_only=false
firefox_runtime_pattern='firefox-extension/(manifest\.json|package\.json|tsconfig(\.build)?\.json|src/|blocked/|popup/|icons/)'
windows_offline_installer_pattern='(api/(src/(lib/windows-offline-installer[^/]*|routes/windows-offline-installer\.ts|services/windows-offline-installer-[^/]+\.service\.ts|server-runtime\.ts)|tests/(windows-offline-installer-[^/]+\.test\.ts|server-runtime\.test\.ts))|scripts/windows-offline-installer-canary\.mjs|tests/windows-offline-installer-canary\.test\.mjs|tests/e2e/ci/run-windows-personalized-offline-installer-e2e\.ps1)'

if [ -n "$changed_files" ] && echo "$changed_files" | grep -Eq '^(.github/workflows/(installer-contracts|prerelease-deb|release-extension|release-scripts)\.yml|scripts/(require-release-quality-gate|select-windows-student-policy-sse-group|select-ci-lanes)\.mjs|scripts/lib/ci-lane-catalog\.mjs|tests/repo-config/)'; then
  non_release_infra_files="$(
    echo "$changed_files" |
      grep -Ev '^(.github/workflows/(installer-contracts|prerelease-deb|release-extension|release-scripts)\.yml|scripts/(require-release-quality-gate|select-windows-student-policy-sse-group|select-ci-lanes)\.mjs|scripts/lib/ci-lane-catalog\.mjs|tests/repo-config/)' || true
  )"
  if [ -z "$non_release_infra_files" ]; then
    release_infra_only=true
    windows_student_policy_sse_reason="Release-infrastructure-only diff: target-platform lanes skipped by contract."
  fi
fi

if [ "$release_infra_only" != "true" ] && echo "$changed_files" | grep -Eq "^(linux/|runtime/|$firefox_runtime_pattern|tests/e2e/(Dockerfile|Dockerfile\.bats-runner|agent-integration\.bats|ci/run-linux-e2e\.sh|docker-compose\.e2e\.yml|docker-e2e-runner\.sh|linux-e2e-tests\.sh|pre-install-validation\.sh|validation/)|package\.json$|package-lock\.json$|scripts/require-release-quality-gate\.mjs$|\.github/actions/(setup-node|build-workspaces)/|\.github/workflows/(e2e-tests|installer-contracts|prerelease-deb|release-extension|release-scripts)\.yml$)"; then
  linux_e2e=true
fi

if [ "$release_infra_only" != "true" ] && echo "$changed_files" | grep -Eq '^(windows/|runtime/|tests/e2e/(Windows-E2E\.Tests\.ps1|ci/run-windows-e2e\.ps1|ci/report-windows-processes\.ps1|validation/)|package\.json$|package-lock\.json$|scripts/require-release-quality-gate\.mjs$|\.github/workflows/(e2e-tests|installer-contracts|prerelease-deb|release-extension|release-scripts)\.yml$)'; then
  windows_e2e=true
fi
if [ "$release_infra_only" != "true" ] && echo "$changed_files" | grep -Eq "^($windows_offline_installer_pattern)$"; then
  windows_e2e=true
fi

if [ "$release_infra_only" != "true" ] && echo "$changed_files" | grep -Eq "^(api/|shared/|linux/|runtime/|$firefox_runtime_pattern|tests/e2e/(Dockerfile\.student|ci/run-linux-student-flow\.sh|student-flow/|validation/)|tests/selenium/|docker-compose\.test\.yml$|package\.json$|package-lock\.json$|scripts/require-release-quality-gate\.mjs$|\.github/actions/setup-node/|\.github/workflows/(e2e-tests|installer-contracts|prerelease-deb|release-extension|release-scripts)\.yml$)"; then
  linux_student_policy=true
fi

if [ "$release_infra_only" != "true" ] && echo "$changed_files" | grep -Eq "^(api/|shared/|windows/|runtime/|$firefox_runtime_pattern|tests/e2e/(ci/(run-windows-student-flow\.ps1|run-windows-browser-boundary-ci\.ps1|DisposableWindowsTarget\.psm1|BrowserBoundaryProbe\.psm1|Test-InstalledBoundaryNative\.ps1|run-windows-offline-installer-exe\.ps1)|student-flow/|validation/)|tests/selenium/|package\.json$|package-lock\.json$|scripts/require-release-quality-gate\.mjs$|\.github/actions/setup-node/|\.github/workflows/(e2e-tests|installer-contracts|prerelease-deb|release-extension|release-scripts)\.yml$)"; then
  windows_student_policy=true
  windows_student_policy_sse_group="$(printf '%s\n' "$changed_files" | node scripts/select-windows-student-policy-sse-group.mjs --from-stdin)"
  windows_student_policy_sse_reason="$(printf '%s\n' "$changed_files" | node scripts/select-windows-student-policy-sse-group.mjs --from-stdin --reason)"
fi

if [ "$release_infra_only" != "true" ] && echo "$changed_files" | grep -Eq '^(windows/|firefox-extension/|tests/e2e/ci/(run-windows-captive-portal-navigation\.ps1|windows-direct-runtime-staging\.ps1|acrylic-dns-spike-helpers\.ps1)$|scripts/run-windows-runner-direct\.mjs$|scripts/lib/windows-direct-diagnostic-modes\.mjs$|\.github/workflows/e2e-tests\.yml$)'; then
  windows_captive_portal=true
fi

if [ "$release_infra_only" != "true" ] && echo "$changed_files" | grep -Eq '^(tests/contracts/scenarios/|tests/e2e/contract-scenarios/|tests/contract-scenarios\.bats$|linux/lib/|tests/e2e/(Dockerfile$|docker-e2e-runner\.sh$|ci/run-linux-e2e\.sh$|ci/run-linux-contract-scenarios\.sh$)|\.github/workflows/e2e-tests\.yml$)'; then
  linux_contract_scenarios=true
fi

if [ "$release_infra_only" != "true" ] && echo "$changed_files" | grep -Eq '^(tests/contracts/scenarios/|tests/e2e/contract-scenarios/|tests/e2e/ci/run-windows-contract-scenarios\.ps1$|tests/e2e/Windows-ContractScenarios\.Tests\.ps1$|windows/lib/Firewall\.psm1$|windows/lib/internal/Firewall\.|\.github/workflows/e2e-tests\.yml$)'; then
  windows_contract_scenarios=true
fi

if [ "$select_all_lanes" = "true" ]; then
  linux_e2e=true
  windows_e2e=true
  linux_student_policy=true
  windows_student_policy=true
  windows_captive_portal=true
  linux_contract_scenarios=true
  windows_contract_scenarios=true
  windows_student_policy_sse_group=full
  windows_student_policy_sse_reason="Push diff base unavailable ($diff_base_reason); selecting every E2E lane for full coverage."
fi

echo "release_infra_only=$release_infra_only" >> "$GITHUB_OUTPUT"
echo "linux_e2e=$linux_e2e" >> "$GITHUB_OUTPUT"
echo "windows_e2e=$windows_e2e" >> "$GITHUB_OUTPUT"
echo "linux_student_policy=$linux_student_policy" >> "$GITHUB_OUTPUT"
echo "windows_student_policy=$windows_student_policy" >> "$GITHUB_OUTPUT"
echo "windows_captive_portal=$windows_captive_portal" >> "$GITHUB_OUTPUT"
echo "linux_contract_scenarios=$linux_contract_scenarios" >> "$GITHUB_OUTPUT"
echo "windows_contract_scenarios=$windows_contract_scenarios" >> "$GITHUB_OUTPUT"
echo "windows_student_policy_sse_group=$windows_student_policy_sse_group" >> "$GITHUB_OUTPUT"
echo "windows_student_policy_sse_reason=$windows_student_policy_sse_reason" >> "$GITHUB_OUTPUT"
{
  echo "### E2E Route Selection"
  echo ""
  echo "- Release infrastructure only: $release_infra_only"
  if [ "$release_infra_only" = "true" ]; then
    echo "- Release-infrastructure-only diff: target-platform lanes skipped by contract."
  fi
  echo "- Diff base: ${base_sha:-none}"
  echo "- Diff base reason: $diff_base_reason"
  echo "- Linux E2E selected: $linux_e2e"
  echo "- Windows E2E selected: $windows_e2e"
  echo "- Linux Student Policy selected: $linux_student_policy"
  echo "- Windows Student Policy selected: $windows_student_policy"
  echo "- Windows Captive Portal selected: $windows_captive_portal"
  echo "- Linux Contract Scenarios selected: $linux_contract_scenarios"
  echo "- Windows Contract Scenarios selected: $windows_contract_scenarios"
  echo "- Windows Student Policy SSE group: $windows_student_policy_sse_group"
  echo "- Windows Student Policy SSE routing reason: $windows_student_policy_sse_reason"
} >> "$GITHUB_STEP_SUMMARY"
