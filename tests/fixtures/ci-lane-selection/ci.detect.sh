#!/usr/bin/env bash
# Frozen oracle for the "Detect changed paths" run block of .github/workflows/ci.yml.
# It is a verbatim copy of that block with only the GitHub expressions below
# replaced by shell variables. Do not edit the body by hand:
# tests/ci-lane-selection-equivalence.test.mjs reverses the mapping and asserts
# that the body still equals the workflow text.
#
# Expression mapping:
#   $EVENT_NAME  <-  ${{ github.event_name }}
#   $PR_BASE_SHA  <-  ${{ github.event.pull_request.base.sha }}
#   $PR_HEAD_SHA  <-  ${{ github.event.pull_request.head.sha }}
#   $HEAD_SHA  <-  ${{ github.sha }}
#   $BEFORE_SHA  <-  ${{ github.event.before }}
# --- oracle body ---
set -euo pipefail

if [ "$EVENT_NAME" = "workflow_dispatch" ]; then
  echo "linux_bound=true" >> "$GITHUB_OUTPUT"
  echo "windows_bound=true" >> "$GITHUB_OUTPUT"
  echo "delivery_contracts=true" >> "$GITHUB_OUTPUT"
  exit 0
fi

if [ "$EVENT_NAME" = "pull_request" ]; then
  base_sha="$PR_BASE_SHA"
  head_sha="$PR_HEAD_SHA"
else
  base_sha="$BEFORE_SHA"
  head_sha="$HEAD_SHA"
fi

changed_files="$(git diff --name-only "$base_sha" "$head_sha" || true)"
if [ -z "$changed_files" ]; then
  changed_files="$(git show --pretty='' --name-only "$head_sha")"
fi

echo "Changed files:"
if [ -n "$changed_files" ]; then
  echo "$changed_files"
else
  echo "(none)"
fi

linux_bound=false
windows_bound=false
delivery_contracts=false
windows_offline_installer_pattern='(api/(src/(lib/windows-offline-installer[^/]*|routes/windows-offline-installer\.ts|services/windows-offline-installer-[^/]+\.service\.ts|server-runtime\.ts)|tests/(windows-offline-installer-[^/]+\.test\.ts|server-runtime\.test\.ts))|scripts/windows-offline-installer-canary\.mjs|tests/windows-offline-installer-canary\.test\.mjs|tests/e2e/ci/run-windows-personalized-offline-installer-e2e\.ps1)'

if echo "$changed_files" | grep -Eq '^(linux/|tests/[^/]+\.bats$|tests/e2e/agent-integration\.bats$|tests/e2e/ci/run-linux-[^/]+\.sh|tests/e2e/Dockerfile|\.github/workflows/ci\.yml$)'; then
  linux_bound=true
fi
if echo "$changed_files" | grep -Eq '^(scripts/require-release-quality-gate\.mjs$|\.github/workflows/(e2e-tests|installer-contracts|prerelease-deb|release-extension|release-scripts)\.yml$)'; then
  linux_bound=true
fi

if echo "$changed_files" | grep -Eq '^(windows/|tests/e2e/Windows-E2E\.Tests\.ps1|tests/e2e/ci/run-windows-pester-isolated\.ps1|tests/e2e/ci/WindowsPesterShardPlan\.psm1|tests/e2e/ci/DisposableWindowsTarget\.psm1|tests/e2e/ci/run-windows-[^/]+\.ps1|tests/e2e/ci/acrylic-dns-spike-helpers\.ps1|tests/e2e/ci/desktop-survival/|tests/windows-(desktop-survival|policy-converter-contrast)-|scripts/(lib/windows-desktop-survival-evidence|validate-windows-(desktop-survival|policy-converter-contrast)-evidence)\.mjs|\.github/workflows/ci\.yml$)'; then
  windows_bound=true
fi
if echo "$changed_files" | grep -Eq "^($windows_offline_installer_pattern)$"; then
  windows_bound=true
fi
if echo "$changed_files" | grep -Eq '^(scripts/require-release-quality-gate\.mjs$|\.github/workflows/(e2e-tests|installer-contracts|prerelease-deb|release-extension|release-scripts)\.yml$)'; then
  windows_bound=true
fi

if echo "$changed_files" | grep -Eq '^(api/|firefox-extension/|windows/|tests/|scripts/require-release-quality-gate\.mjs$|\.github/workflows/(ci|e2e-tests|installer-contracts|prerelease-deb|release-extension|release-scripts)\.yml$)'; then
  delivery_contracts=true
fi

echo "linux_bound=$linux_bound" >> "$GITHUB_OUTPUT"
echo "windows_bound=$windows_bound" >> "$GITHUB_OUTPUT"
echo "delivery_contracts=$delivery_contracts" >> "$GITHUB_OUTPUT"
