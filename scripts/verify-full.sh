#!/usr/bin/env bash

set -euo pipefail

export OPENPATH_VERIFY_HEAD="${OPENPATH_VERIFY_HEAD:-HEAD}"

if [[ -z "${OPENPATH_VERIFY_BASE:-}" ]]; then
  if git rev-parse --verify --quiet origin/main >/dev/null; then
    OPENPATH_VERIFY_BASE="$(git merge-base origin/main "$OPENPATH_VERIFY_HEAD")"
  elif git rev-parse --verify --quiet HEAD~1 >/dev/null; then
    OPENPATH_VERIFY_BASE="HEAD~1"
  else
    OPENPATH_VERIFY_BASE=""
  fi
  export OPENPATH_VERIFY_BASE
fi

# Give this checkout its own test database. Coverage and e2e recreate it with
# `down -v`, so two checkouts (the shared one and an agent worktree) sharing the
# default project, container name and port 5433 would destroy each other's
# database or fail with "port is already allocated". The name is stable per
# checkout so a later run cleans up one that was interrupted; the port is any
# free one. Callers that export these variables keep their values.
if [[ -z "${OPENPATH_TEST_DB_CONTAINER:-}" ]]; then
  checkout_id="$(printf '%s' "$PWD" | sha1sum | cut -c1-8)"
  export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-openpath-verify-$checkout_id}"
  export OPENPATH_TEST_DB_CONTAINER="openpath-test-db-$checkout_id"
fi
if [[ -z "${OPENPATH_TEST_DB_PORT:-}" ]]; then
  OPENPATH_TEST_DB_PORT="$(node -e "const s=require('node:net').createServer();s.listen(0,'127.0.0.1',()=>{console.log(s.address().port);s.close();});")"
  export OPENPATH_TEST_DB_PORT
fi
export DB_PORT="$OPENPATH_TEST_DB_PORT"
if [[ -z "${OPENPATH_E2E_API_PORT:-}" ]]; then
  OPENPATH_E2E_API_PORT="$(node -e "const s=require('node:net').createServer();s.listen(0,'127.0.0.1',()=>{console.log(s.address().port);s.close();});")"
  export OPENPATH_E2E_API_PORT
fi
echo "Test database: project ${COMPOSE_PROJECT_NAME:-default}, container $OPENPATH_TEST_DB_CONTAINER, port $OPENPATH_TEST_DB_PORT; e2e API port $OPENPATH_E2E_API_PORT"
trap 'docker compose -f docker-compose.test.yml down -v >/dev/null 2>&1 || true' EXIT

npx concurrently --group --names 'static,checks,security' 'npm:verify:static' 'npm:verify:checks' 'npm:verify:security'
npm run verify:coverage
npm run verify:unit

# E2E stage: unconditional by default. Path-scoped ONLY when the pre-push hook provided the
# pushed range (OPENPATH_PREPUSH_REMOTE_SHA / OPENPATH_PREPUSH_LOCAL_SHA); a manual
# `npm run verify:full` never sets those variables and always runs e2e. The scope check prints
# its per-file reasoning to stderr; only a clean `skip` on stdout skips (crash -> run).
if [[ "${OPENPATH_VERIFY_E2E:-}" == "1" ]]; then
  echo "e2e: RUN (forced by OPENPATH_VERIFY_E2E=1)"
  npm run e2e:full
elif [[ -n "${OPENPATH_PREPUSH_REMOTE_SHA:-}" && -n "${OPENPATH_PREPUSH_LOCAL_SHA:-}" ]]; then
  e2e_scope_decision="$(node scripts/e2e-scope-check.mjs || echo run)"
  if [[ "$e2e_scope_decision" == "skip" ]]; then
    echo "e2e: SKIP (scope report above; force with OPENPATH_VERIFY_E2E=1 git push)"
  else
    npm run e2e:full
  fi
else
  npm run e2e:full
fi
