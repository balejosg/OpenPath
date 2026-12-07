#!/usr/bin/env bash
# Frozen oracle for the "Detect changed paths" run block of .github/workflows/installer-contracts.yml.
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
  echo "installer_contracts=true" >> "$GITHUB_OUTPUT"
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

installer_contracts=false

if echo "$changed_files" | grep -Eq '^(VERSION|package(-lock)?\.json|linux/|firefox-extension/|tests/e2e/|tests/install\.bats|scripts/require-release-quality-gate\.mjs$|\.github/workflows/(installer-contracts|release-scripts|release-extension|prerelease-deb|e2e-tests)\.yml$)'; then
  installer_contracts=true
fi

echo "installer_contracts=$installer_contracts" >> "$GITHUB_OUTPUT"
