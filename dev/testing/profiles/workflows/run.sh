#!/usr/bin/env bash
# Start DartClaw with the workflows testing profile.
#
# Server mode (default):
#   bash dev/testing/profiles/workflows/run.sh [extra serve args...]
#   bash dev/testing/profiles/workflows/run.sh --port 4000
#
# CLI commands:
#   bash dev/testing/profiles/workflows/run.sh workflow list
#   bash dev/testing/profiles/workflows/run.sh workflow run implement-plan -v 'FEATURE=...'
#   bash dev/testing/profiles/workflows/run.sh workflow status <run-id>
#   bash dev/testing/profiles/workflows/run.sh workflow validate <file.yaml>
#   bash dev/testing/profiles/workflows/run.sh tasks show <task-id> --json

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../postgres.sh"
SEED_DIR="${SCRIPT_DIR}/data"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"

if [ ! -d "${REPO_ROOT}/apps/dartclaw_cli" ]; then
  echo "Error: cannot resolve dartclaw repo root from ${SCRIPT_DIR}" >&2
  exit 1
fi

# Generated asset libraries are gitignored; emit them before running from source.
dart run "${REPO_ROOT}/dev/tools/embed_assets.dart" >/dev/null

# The server keeps its state across runs (sessions, tasks, the fixture checkout
# under projects/) in a working directory outside the tracked seed, because a
# new installation accepts only dartclaw.yaml in its data directory. Override it
# with DARTCLAW_WORKFLOWS_DATA_DIR.
DATA_DIR="${DARTCLAW_WORKFLOWS_DATA_DIR:-${REPO_ROOT}/.agent_temp/testing/workflows-profile}"
case "${1:-}" in
  ''|-*)
    if [ -z "${DARTCLAW_POSTGRES_URL:-}" ]; then
      echo "Set DARTCLAW_POSTGRES_URL to a dedicated PostgreSQL 14+ database: this profile keeps its data." >&2
      exit 1
    fi
    mkdir -p "${DATA_DIR}"
    profile_install "${SEED_DIR}" "${DATA_DIR}"
    ;;
  *)
    # Before the first server start, commands use the seed, so that the default
    # working directory stays installable. A directory you name gets a plain copy.
    if [ -n "${DARTCLAW_WORKFLOWS_DATA_DIR:-}" ]; then
      mkdir -p "${DATA_DIR}"
      [ -e "${DATA_DIR}/dartclaw.yaml" ] || cp -R "${SEED_DIR}/." "${DATA_DIR}/"
    elif [ ! -e "${DATA_DIR}/.dartclaw-installation" ]; then
      DATA_DIR="${SEED_DIR}"
    fi
    ;;
esac

DATA_DIR_ABS="$(cd "${DATA_DIR}" && pwd)"
TEMPLATE_CONFIG="${DATA_DIR_ABS}/dartclaw.yaml"
RUNTIME_CONFIG="${DATA_DIR_ABS}/.workflows.runtime.yaml"

# Substitute placeholders into a runtime YAML so we don't dirty the tracked
# template. __WORKFLOW_WORKSPACE_DIR__ is only substituted when the profile
# ships a seed workflow-workspace/ directory; otherwise the runtime
# auto-materializes the built-in workspace under <dataDir>/workflow-workspace/.
escape_sed() {
  local val="$1"
  val=${val//\\/\\\\}
  val=${val//&/\\&}
  val=${val//|/\\|}
  printf '%s\n' "$val"
}

if [ -d "${DATA_DIR_ABS}/workflow-workspace" ]; then
  WORKFLOW_WORKSPACE_DIR_ABS="$(cd "${DATA_DIR_ABS}/workflow-workspace" && pwd)"
  sed -e "s|__WORKFLOW_WORKSPACE_DIR__|$(escape_sed "${WORKFLOW_WORKSPACE_DIR_ABS}")|g" \
      -e "s|__DATA_DIR__|$(escape_sed "${DATA_DIR_ABS}")|g" \
      "${TEMPLATE_CONFIG}" > "${RUNTIME_CONFIG}"
else
  sed -e "s|__DATA_DIR__|$(escape_sed "${DATA_DIR_ABS}")|g" \
      "${TEMPLATE_CONFIG}" > "${RUNTIME_CONFIG}"
fi

# Resolve GITHUB_TOKEN: environment, then the fixture-local askpass file, then
# the operator's gh login. The server reaches GitHub over the REST API with a
# bearer token from `credentials.github-main` (pr_creator.dart), so it cannot
# use a gh keyring session the way the CLI does; the gh tier bridges that gap
# and mirrors _githubTokenFromEnvOrGh in workflow_e2e_integration_test.dart, so
# the profile and the automated e2e resolve the same credential the same way.
if [ -z "${GITHUB_TOKEN:-}" ] && [ -f "${DATA_DIR_ABS}/git-askpass/.git-askpass-github-main.token" ]; then
  GITHUB_TOKEN_VALUE="$(tr -d '\r\n' < "${DATA_DIR_ABS}/git-askpass/.git-askpass-github-main.token")"
  if [ -n "${GITHUB_TOKEN_VALUE}" ]; then
    export GITHUB_TOKEN="${GITHUB_TOKEN_VALUE}"
  fi
fi
if [ -z "${GITHUB_TOKEN:-}" ] && command -v gh >/dev/null 2>&1; then
  GITHUB_TOKEN_VALUE="$(gh auth token 2>/dev/null | tr -d '\r\n')"
  if [ -n "${GITHUB_TOKEN_VALUE}" ]; then
    export GITHUB_TOKEN="${GITHUB_TOKEN_VALUE}"
  fi
fi
unset GITHUB_TOKEN_VALUE

chmod 600 "${DATA_DIR_ABS}/gateway_token" 2>/dev/null || true

resolve_snapshot() {
  local sdk_version snapshot
  sdk_version="$(dart --version 2>&1 | sed -n 's/^Dart SDK version: \([0-9][0-9.]*\).*/\1/p' | head -n 1)"
  if [ -n "${sdk_version}" ]; then
    snapshot="${REPO_ROOT}/.dart_tool/pub/bin/dartclaw_cli/dartclaw.dart-${sdk_version}.snapshot"
    if [ -f "${snapshot}" ]; then
      printf '%s\n' "${snapshot}"
      return 0
    fi
  fi
  snapshot="$(ls -1t "${REPO_ROOT}/.dart_tool/pub/bin/dartclaw_cli/dartclaw.dart-"*.snapshot 2>/dev/null | head -n 1 || true)"
  if [ -n "${snapshot}" ]; then
    printf '%s\n' "${snapshot}"
  fi
}

cd "${REPO_ROOT}"

run_cli() {
  if [ "${DARTCLAW_TEST_USE_SNAPSHOT:-0}" = "1" ]; then
    local snapshot
    snapshot="$(resolve_snapshot)"
    if [ -n "${snapshot}" ]; then
      exec dart "${snapshot}" --config "${RUNTIME_CONFIG}" "$@"
    fi
  fi

  if printf '%s\n' "$*" | grep -q -- ' --json\|^--json\| --json$\|^--json$'; then
    dart run dartclaw_cli:dartclaw --config "${RUNTIME_CONFIG}" "$@" | awk '
      BEGIN { started = 0 }
      {
        if (!started) {
          gsub(/Running build hooks\.\.\./, "")
          if (length($0) == 0) {
            next
          }
          started = 1
        }
        print
        fflush()
      }
    '
  else
    exec dart run dartclaw_cli:dartclaw --config "${RUNTIME_CONFIG}" "$@"
  fi
}

if [ $# -eq 0 ]; then
  if [ "${DARTCLAW_TEST_USE_SNAPSHOT:-0}" = "1" ]; then
    SNAPSHOT="$(resolve_snapshot)"
    if [ -n "${SNAPSHOT}" ]; then
      exec dart "${SNAPSHOT}" --config "${RUNTIME_CONFIG}" serve --dev --data-dir "${DATA_DIR_ABS}"
    fi
  fi
  exec dart run dartclaw_cli:dartclaw --config "${RUNTIME_CONFIG}" serve --dev --data-dir "${DATA_DIR_ABS}"
fi

case "${1:-}" in
  -*)
    if [ "${DARTCLAW_TEST_USE_SNAPSHOT:-0}" = "1" ]; then
      SNAPSHOT="$(resolve_snapshot)"
      if [ -n "${SNAPSHOT}" ]; then
        exec dart "${SNAPSHOT}" --config "${RUNTIME_CONFIG}" serve --dev --data-dir "${DATA_DIR_ABS}" "$@"
      fi
    fi
    exec dart run dartclaw_cli:dartclaw --config "${RUNTIME_CONFIG}" serve --dev --data-dir "${DATA_DIR_ABS}" "$@"
    ;;
  workflow)
    shift
    run_cli workflow "$@"
    ;;
  *)
    run_cli "$@"
    ;;
esac
