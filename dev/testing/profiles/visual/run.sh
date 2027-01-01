#!/usr/bin/env bash
# Start DartClaw with the visual testing profile (desktop and mobile visual
# smoke). Seeds PostgreSQL before serving: accepted, failed and review tasks;
# completed, failed and awaitingApproval workflow runs with step tasks; a
# push-back round and gate rounds; run origins; `daily-summary` and `test-job`
# prompt-job runs; turns and status events.
#
# Usage: bash dev/testing/profiles/visual/run.sh [extra args...]
# Example: bash dev/testing/profiles/visual/run.sh --port 4000

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../postgres.sh"
SEED_DIR="${SCRIPT_DIR}/data"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"

if [ ! -d "${REPO_ROOT}/apps/dartclaw_cli" ]; then
  echo "Error: cannot resolve dartclaw repo root from ${SCRIPT_DIR}" >&2
  exit 1
fi

# Run against a writable copy of the seeded data so the runtime's session /
# message / db writes don't dirty the tracked seed files. Override with
# DARTCLAW_VISUAL_DATA_DIR=<path> to debug persistent state across runs.
if [ -n "${DARTCLAW_VISUAL_DATA_DIR:-}" ]; then
  DATA_DIR="${DARTCLAW_VISUAL_DATA_DIR}"
  mkdir -p "${DATA_DIR}"
  trap profile_postgres_stop EXIT
else
  DATA_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dartclaw-visual-XXXXXX")"
  trap 'profile_postgres_stop; rm -rf "${DATA_DIR}"' EXIT
fi

DATA_DIR="$(cd "${DATA_DIR}" && pwd)"
CONFIG="${DATA_DIR}/dartclaw.yaml"
profile_postgres_start

# The seed loads implement-plan from the generated workflow assets, code-review and
# propose-improvements from plugin/workflows/, and approval-demo from the data directory.
dart run "${REPO_ROOT}/dev/tools/embed_assets.dart" >/dev/null
seed_tool() {
  dart --packages="${REPO_ROOT}/.dart_tool/package_config.json" \
    "${REPO_ROOT}/apps/dartclaw_cli/tool/seed_visual_profile.dart" \
    --config "${CONFIG}" --data-dir "${DATA_DIR}" "$@"
}
# A new installation accepts only its configuration, so the seed files follow it.
if [ ! -e "${DATA_DIR}/.dartclaw-installation" ]; then
  [ -e "${CONFIG}" ] || cp "${SEED_DIR}/dartclaw.yaml" "${CONFIG}"
  seed_tool --install-only
  cp -R "${SEED_DIR}/." "${DATA_DIR}/"
fi
chmod 600 "${DATA_DIR}/gateway_token" 2>/dev/null || true
mkdir -p "${DATA_DIR}/workflows/custom"
cp "${SCRIPT_DIR}/../shared-workflows/approval-demo.yaml" "${DATA_DIR}/workflows/custom/"
seed_tool

cd "${DATA_DIR}"

if [ "${DARTCLAW_TEST_USE_SNAPSHOT:-0}" = "1" ]; then
  SDK_VERSION="$(dart --version 2>&1 | sed -n 's/^Dart SDK version: \([0-9][0-9.]*\).*/\1/p' | head -n 1)"
  SNAPSHOT="${REPO_ROOT}/.dart_tool/pub/bin/dartclaw_cli/dartclaw.dart-${SDK_VERSION}.snapshot"
  if [ ! -f "${SNAPSHOT}" ]; then
    SNAPSHOT="$(ls -1t "${REPO_ROOT}/.dart_tool/pub/bin/dartclaw_cli/dartclaw.dart-"*.snapshot 2>/dev/null | head -n 1 || true)"
  fi
  if [ -n "${SNAPSHOT}" ] && [ -f "${SNAPSHOT}" ] && dart "${SNAPSHOT}" --version >/dev/null 2>&1; then
    dart "${SNAPSHOT}" --config "${CONFIG}" serve --dev --data-dir "${DATA_DIR}" --source-dir "${REPO_ROOT}" "$@"
    exit $?
  fi
fi

dart \
  --packages="${REPO_ROOT}/.dart_tool/package_config.json" \
  "${REPO_ROOT}/apps/dartclaw_cli/bin/dartclaw.dart" \
  --config "${CONFIG}" serve --dev --data-dir "${DATA_DIR}" --source-dir "${REPO_ROOT}" "$@"
