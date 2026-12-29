#!/usr/bin/env bash
# Start DartClaw with the channels testing profile (WhatsApp, Signal, Google Chat
# and Slack; the Slack block is off until the owner enables it). Installs the
# approval-gated workflow the run-loop scenarios start.
# See dev/testing/channel-e2e-manual.md for the hardware
# pairing flow and the Slack setup this profile is designed to drive.
#
# Usage: bash dev/testing/profiles/channels/run.sh [extra args...]
# Example: bash dev/testing/profiles/channels/run.sh --port 4000

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/../postgres.sh"
SEED_DIR="${SCRIPT_DIR}/data"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"

if [ ! -d "${REPO_ROOT}/apps/dartclaw_cli" ]; then
  echo "Error: cannot resolve dartclaw repo root from ${SCRIPT_DIR}" >&2
  exit 1
fi

# Unset JAVA_HOME so signal-cli uses its Homebrew-bundled Java
unset JAVA_HOME

# Run against a writable copy of the seeded data so the runtime's session /
# message / db writes don't dirty the tracked seed files. Override with
# DARTCLAW_CHANNELS_DATA_DIR=<path> to debug persistent state across runs.
if [ -n "${DARTCLAW_CHANNELS_DATA_DIR:-}" ]; then
  DATA_DIR="${DARTCLAW_CHANNELS_DATA_DIR}"
  mkdir -p "${DATA_DIR}"
  if [ ! -e "${DATA_DIR}/dartclaw.yaml" ]; then
    cp -R "${SEED_DIR}/." "${DATA_DIR}/"
  fi
  trap profile_postgres_stop EXIT
else
  DATA_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dartclaw-channels-XXXXXX")"
  trap 'profile_postgres_stop; rm -rf "${DATA_DIR}"' EXIT
  cp -R "${SEED_DIR}/." "${DATA_DIR}/"
fi

CONFIG="${DATA_DIR}/dartclaw.yaml"
chmod 600 "${DATA_DIR}/gateway_token" 2>/dev/null || true
mkdir -p "${DATA_DIR}/workflows/custom"
cp "${SCRIPT_DIR}/../shared-workflows/approval-demo.yaml" "${DATA_DIR}/workflows/custom/"
profile_postgres_start

cd "${DATA_DIR}"

if [ "${DARTCLAW_TEST_USE_SNAPSHOT:-0}" = "1" ]; then
  SDK_VERSION="$(dart --version 2>&1 | sed -n 's/^Dart SDK version: \([0-9][0-9.]*\).*/\1/p' | head -n 1)"
  SNAPSHOT="${REPO_ROOT}/.dart_tool/pub/bin/dartclaw_cli/dartclaw.dart-${SDK_VERSION}.snapshot"
  if [ ! -f "${SNAPSHOT}" ]; then
    SNAPSHOT="$(ls -1t "${REPO_ROOT}/.dart_tool/pub/bin/dartclaw_cli/dartclaw.dart-"*.snapshot 2>/dev/null | head -n 1 || true)"
  fi
  if [ -n "${SNAPSHOT}" ] && [ -f "${SNAPSHOT}" ]; then
    dart "${SNAPSHOT}" --config "${CONFIG}" serve --dev --data-dir "${DATA_DIR}" --source-dir "${REPO_ROOT}" "$@"
    exit $?
  fi
fi

# Generated asset libraries are gitignored; emit them before running from source.
dart run "${REPO_ROOT}/dev/tools/embed_assets.dart" >/dev/null

dart \
  --packages="${REPO_ROOT}/.dart_tool/package_config.json" \
  "${REPO_ROOT}/apps/dartclaw_cli/bin/dartclaw.dart" \
  --config "${CONFIG}" serve --dev --data-dir "${DATA_DIR}" --source-dir "${REPO_ROOT}" "$@"
