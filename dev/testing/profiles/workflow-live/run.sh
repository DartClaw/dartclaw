#!/usr/bin/env bash
# Live workflow integration runner.
#
# Encodes the explicit integration-tagged files and --run-skipped requirement.
# The workspace root has no default test/ directory, so plain `dart test -t
# integration` is not a valid full live workflow gate for this repository.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"

if [ ! -d "${REPO_ROOT}/packages/dartclaw_workflow" ]; then
  echo "Error: cannot resolve dartclaw repo root from ${SCRIPT_DIR}" >&2
  exit 1
fi

usage() {
  cat <<'EOF'
Usage:
  bash dev/testing/profiles/workflow-live/run.sh --canary <name> [-- <dart test args...>]
  bash dev/testing/profiles/workflow-live/run.sh --full [--skip-e2e] [-- <dart test args...>]
  bash dev/testing/profiles/workflow-live/run.sh --e2e [-- <dart test args...>]
  bash dev/testing/profiles/workflow-live/run.sh --list

Modes:
  --full               Full live sweep. Add --skip-e2e to exclude the heavy
                       multi-minute real-provider agent e2e (tag: live-e2e),
                       keeping the fast integration tests as a quick gate.
  --e2e                Run only the heavy real-provider agent e2e
                       (implement-plan, merge-resolve; tag: live-e2e).
  --canary <name>      Single targeted canary (see below).
  --skip-preflight     Skip the fail-fast provider preflight (version, codex
                       bundled-tool run check, pinned role-model
                       round-trips). Combines with any execute mode.

Canaries:
  core                 Real core bridge protocol smoke.
  user-plugins         User-only plugin consumption in Claude and Codex,
                       including Claude tool denials and Codex dedicated homes,
                       and the DartClaw plugin installed from this checkout.
  step-isolation       Live workflow step/output contract probes. Two files,
                       two providers by design: the env-export canary pins
                       codex, the step/declared-output suite pins claude
                       (only Claude's harness enforces an output schema).
                       Each skips itself when its binary is absent.
  background-subagent  Turn-boundary probe: a workflow step that leaves an
                       Agent running in the background must still succeed
                       with the agent's marker present (Claude only).
  implement-plan       implement-plan E2E on a plan directory and on one
                       story's spec.
  merge-resolve        Live merge-resolve conflict workflow.
  server               Server integration files.
  cli                  CLI live integration files.

Environment:
  DARTCLAW_TEST_LOG_DIR         Log directory. Defaults to .agent_temp/.
  DARTCLAW_TEST_POSTGRES_URL    Disposable PostgreSQL 14+ database for agent E2E.
                                Without it, the runner starts a disposable
                                PostgreSQL 14 container through Docker.
  DARTCLAW_TEST_PROVIDER        Provider preset for workflow E2E fixtures.
  DARTCLAW_TEST_WORKFLOW_MODEL  Pins the workflow coordinator model; Codex
                                preflight probes distinct configurations.
                                Defaults to the E2EFixture preset.
  DARTCLAW_TEST_PLANNER_MODEL   Pins the planner model; Codex preflight probes it.
                                Defaults to the E2EFixture preset.
  DARTCLAW_TEST_EXECUTOR_MODEL  Pins the executor model used by the preflight
                                round-trip and the hermetic codex config.toml.
                                Defaults to the E2EFixture preset.
  DARTCLAW_TEST_REVIEWER_MODEL  Pins the reviewer model; Codex preflight probes
                                distinct overrides. Defaults to the fixture preset.

Codex runs require the AndThen plugin under ~/.codex/plugins/cache/andthen. This
script copies and enables it in a hermetic CODEX_HOME under the log dir, installs
the dartclaw plugin there from this checkout, seeds auth.json, and pins the
executor model so operator config cannot override the fixtures.

Claude runs use your own dartclaw plugin, which must be at this checkout's
version. dev/tools/dartclaw-workflows/README.md gives the commands to install it
and to refresh it after a skill edit.
EOF
}

FULL_FILES=(
  "packages/dartclaw_core/test/integration/direct_bridge_test.dart"
  "packages/dartclaw_workflow/test/workflow/step_artifacts_env_live_canary_test.dart"
  "packages/dartclaw_workflow/test/workflow/claude_user_plugin_inheritance_test.dart"
  "packages/dartclaw_workflow/test/workflow/codex_user_plugin_inheritance_test.dart"
  "packages/dartclaw_workflow/test/workflow/dartclaw_plugin_live_test.dart"
  "packages/dartclaw_workflow/test/workflow/workflow_step_isolation_test.dart"
  "packages/dartclaw_workflow/test/workflow/workflow_e2e_integration_test.dart"
  "packages/dartclaw_workflow/test/workflow/merge_resolve_integration_test.dart"
  "packages/dartclaw_runtime/test/integration/crash_recovery_smoke_test.dart"
  "packages/dartclaw_runtime/test/integration/turn_governance_integration_test.dart"
  "packages/dartclaw_runtime/test/runtime/server_builder_integration_test.dart"
  "apps/dartclaw_cli/test/commands/reload_trigger_service_sigusr1_test.dart"
)

FILES=()
NAME_FILTER=""
MODE=""
SKIP_E2E=0
SKIP_PREFLIGHT=0
EXTRA_ARGS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --full)
      MODE="full"
      shift
      ;;
    --e2e)
      MODE="e2e"
      shift
      ;;
    --skip-e2e)
      SKIP_E2E=1
      shift
      ;;
    --skip-preflight)
      SKIP_PREFLIGHT=1
      shift
      ;;
    --canary)
      if [ $# -lt 2 ]; then
        echo "Error: --canary requires a name" >&2
        usage >&2
        exit 2
      fi
      MODE="canary"
      CANARY="$2"
      shift 2
      ;;
    --list)
      usage
      exit 0
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    --)
      shift
      EXTRA_ARGS=("$@")
      break
      ;;
    *)
      echo "Error: unknown argument: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ -z "${MODE}" ]; then
  echo "Error: choose --canary <name>, --full, or --e2e" >&2
  usage >&2
  exit 2
fi

if [ "${SKIP_E2E}" -eq 1 ] && [ "${MODE}" = "e2e" ]; then
  echo "Error: --skip-e2e cannot be combined with --e2e (it would exclude every selected test)" >&2
  exit 2
fi

case "${MODE}:${CANARY:-}" in
  full:)
    FILES=("${FULL_FILES[@]}")
    LOG_LABEL="full"
    ;;
  e2e:)
    FILES=(
      "packages/dartclaw_workflow/test/workflow/workflow_e2e_integration_test.dart"
      "packages/dartclaw_workflow/test/workflow/merge_resolve_integration_test.dart"
    )
    LOG_LABEL="e2e"
    ;;
  canary:core)
    FILES=("packages/dartclaw_core/test/integration/direct_bridge_test.dart")
    LOG_LABEL="canary-core"
    ;;
  canary:step-isolation)
    FILES=(
      "packages/dartclaw_workflow/test/workflow/step_artifacts_env_live_canary_test.dart"
      "packages/dartclaw_workflow/test/workflow/workflow_step_isolation_test.dart"
    )
    LOG_LABEL="canary-step-isolation"
    ;;
  canary:user-plugins)
    FILES=(
      "packages/dartclaw_workflow/test/workflow/claude_user_plugin_inheritance_test.dart"
      "packages/dartclaw_workflow/test/workflow/codex_user_plugin_inheritance_test.dart"
      "packages/dartclaw_workflow/test/workflow/dartclaw_plugin_live_test.dart"
    )
    LOG_LABEL="canary-user-plugins"
    ;;
  canary:background-subagent)
    FILES=("packages/dartclaw_workflow/test/workflow/workflow_step_isolation_test.dart")
    NAME_FILTER="backgrounded subagent survives"
    LOG_LABEL="canary-background-subagent"
    ;;
  canary:implement-plan)
    FILES=("packages/dartclaw_workflow/test/workflow/workflow_e2e_integration_test.dart")
    NAME_FILTER="implement-plan e2e"
    LOG_LABEL="canary-implement-plan"
    ;;
  canary:merge-resolve)
    FILES=("packages/dartclaw_workflow/test/workflow/merge_resolve_integration_test.dart")
    LOG_LABEL="canary-merge-resolve"
    ;;
  canary:server)
    FILES=(
      "packages/dartclaw_runtime/test/integration/crash_recovery_smoke_test.dart"
      "packages/dartclaw_runtime/test/integration/turn_governance_integration_test.dart"
    )
    LOG_LABEL="canary-server"
    ;;
  canary:cli)
    FILES=(
      "packages/dartclaw_runtime/test/runtime/server_builder_integration_test.dart"
      "apps/dartclaw_cli/test/commands/reload_trigger_service_sigusr1_test.dart"
    )
    LOG_LABEL="canary-cli"
    ;;
  canary:*)
    echo "Error: unknown canary: ${CANARY}" >&2
    usage >&2
    exit 2
    ;;
esac

# Provider and role models use the fixture defaults unless overridden.
# Opt into Claude Sonnet with DARTCLAW_TEST_PROVIDER=claude.

# Role-model defaults and planner effort mirror the E2EFixture presets in
# packages/dartclaw_workflow/test/fixtures/e2e_fixture.dart — keep them in sync so
# preflight checks the same configurations the tests resolve to. The hermetic
# codex config.toml keeps the executor model as the fallback for unpinned turns.
PROVIDER="${DARTCLAW_TEST_PROVIDER:-codex}"
case "${PROVIDER}" in
  codex)
    WORKFLOW_MODEL="${DARTCLAW_TEST_WORKFLOW_MODEL:-gpt-5.6-luna}"
    PLANNER_MODEL="${DARTCLAW_TEST_PLANNER_MODEL:-gpt-5.6-luna}"
    PLANNER_EFFORT="medium"
    EXECUTOR_MODEL="${DARTCLAW_TEST_EXECUTOR_MODEL:-gpt-5.6-luna}"
    REVIEWER_MODEL="${DARTCLAW_TEST_REVIEWER_MODEL:-gpt-5.6-luna}"
    ;;
  claude)
    EXECUTOR_MODEL="${DARTCLAW_TEST_EXECUTOR_MODEL:-claude-sonnet-5}"
    ;;
  *)
    EXECUTOR_MODEL="${DARTCLAW_TEST_EXECUTOR_MODEL:-}"
    ;;
esac

install_dartclaw_plugin() {
  local output
  if ! output="$(codex plugin marketplace add "${REPO_ROOT}" 2>&1 && codex plugin add dartclaw@dartclaw 2>&1)"; then
    echo "Error: installing the dartclaw plugin from ${REPO_ROOT} into ${CODEX_HOME} failed:" >&2
    echo "${output}" >&2
    exit 1
  fi
}

LOG_DIR="${DARTCLAW_TEST_LOG_DIR:-${REPO_ROOT}/.agent_temp}"
mkdir -p "${LOG_DIR}"

POSTGRES_CONTAINER=""
cleanup_postgres() {
  if [ -n "${POSTGRES_CONTAINER}" ]; then
    docker rm -f -v "${POSTGRES_CONTAINER}" >/dev/null
  fi
}
trap cleanup_postgres EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "${MODE}" = "e2e" ] || { [ "${MODE}" = "full" ] && [ "${SKIP_E2E}" -eq 0 ]; } || \
  { [ "${MODE}" = "canary" ] && { [ "${CANARY}" = "implement-plan" ] || [ "${CANARY}" = "merge-resolve" ]; }; }; then
  if [ -n "${DARTCLAW_TEST_POSTGRES_URL:-}" ]; then
    echo "Using supplied disposable PostgreSQL database for live workflow E2E."
  else
    if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
      echo "Error: live workflow E2E requires DARTCLAW_TEST_POSTGRES_URL (disposable PostgreSQL 14+) or running Docker." >&2
      exit 2
    fi
    POSTGRES_CONTAINER="$(docker run -d --rm -e POSTGRES_PASSWORD=PostgresFixturePasswordX9 -e POSTGRES_DB=dartclaw_test \
      -p 127.0.0.1::5432 \
      postgres:14@sha256:816cf7d06ec33116c8f54cf14197085be89f25291686229485ee7d53a785b901)"
    ready=false
    for ((attempt = 0; attempt < 60; attempt++)); do
      if docker exec "${POSTGRES_CONTAINER}" pg_isready --host 127.0.0.1 --username postgres --dbname dartclaw_test >/dev/null 2>&1; then
        ready=true
        break
      fi
      sleep 1
    done
    if [ "${ready}" != true ]; then
      echo "Error: PostgreSQL did not become ready within 60 attempts." >&2
      docker logs "${POSTGRES_CONTAINER}" >&2
      exit 2
    fi
    address="$(docker port "${POSTGRES_CONTAINER}" 5432/tcp)"
    export DARTCLAW_TEST_POSTGRES_URL="postgres://postgres:PostgresFixturePasswordX9@${address}/dartclaw_test?sslmode=disable"
    echo "Started disposable PostgreSQL 14 for live workflow E2E."
  fi
fi

# Hermetic CODEX_HOME (codex only). Operator dotfiles (~/.codex/config.toml
# model/effort overrides) must not leak into codex spawns that don't pass
# --model — skill-introspection probes and direct executeTurn calls fall back to
# CODEX_HOME/config.toml otherwise. Seed auth and the required AndThen plugin
# from the operator home, install the dartclaw plugin from this checkout, pin the
# executor model, and export so it reaches
# `dart test` → Platform.environment → the sanitized spawn passthrough.
if [ "${PROVIDER}" = "codex" ]; then
  SEED_CODEX_HOME="${CODEX_HOME:-${HOME}/.codex}"
  if [ ! -f "${SEED_CODEX_HOME}/auth.json" ]; then
    echo "Error: no codex auth.json at ${SEED_CODEX_HOME}/auth.json — run \`codex login\` first." >&2
    exit 1
  fi
  ANDTHEN_PLUGIN_CACHE="${SEED_CODEX_HOME}/plugins/cache/andthen"
  if [ ! -d "${ANDTHEN_PLUGIN_CACHE}" ]; then
    echo "Error: AndThen Codex plugin is not installed under ${ANDTHEN_PLUGIN_CACHE}." >&2
    exit 1
  fi
  ANDTHEN_PLUGIN_MANIFEST="$(find "${ANDTHEN_PLUGIN_CACHE}" -path '*/.codex-plugin/plugin.json' -type f -print -quit 2>/dev/null || true)"
  if [ -z "${ANDTHEN_PLUGIN_MANIFEST}" ]; then
    echo "Error: AndThen Codex plugin is not installed under ${ANDTHEN_PLUGIN_CACHE}." >&2
    exit 1
  fi
  CODEX_HOME_DIR="${LOG_DIR}/codex-home"
  rm -rf "${CODEX_HOME_DIR}"
  mkdir -p "${CODEX_HOME_DIR}/plugins/cache"
  chmod 700 "${CODEX_HOME_DIR}"
  cp "${SEED_CODEX_HOME}/auth.json" "${CODEX_HOME_DIR}/auth.json"
  cp -R "${ANDTHEN_PLUGIN_CACHE}" "${CODEX_HOME_DIR}/plugins/cache/andthen"
  printf 'model = "%s"\n\n[plugins."andthen@andthen"]\nenabled = true\n' \
    "${EXECUTOR_MODEL}" >"${CODEX_HOME_DIR}/config.toml"
  export CODEX_HOME="${CODEX_HOME_DIR}"
  # Installed, not copied from a cache: the run's plugin check reads the
  # marketplace registration, and the home is new, so the skills are current.
  install_dartclaw_plugin
fi
LOG_FILE="${LOG_DIR}/workflow-live-${LOG_LABEL}-$(date '+%Y%m%d-%H%M%S').log"

cd "${REPO_ROOT}"

# Portable ~N-second wall-clock cap: macOS has no coreutils `timeout`. Background
# the command, poll for exit, kill on expiry. Combined output goes to $2. Returns
# the command's exit code, or 124 on timeout.
run_with_timeout() {
  local timeout_secs="$1" output_file="$2"
  shift 2
  "$@" >"${output_file}" 2>&1 &
  local cmd_pid=$! waited=0
  while kill -0 "${cmd_pid}" 2>/dev/null; do
    if [ "${waited}" -ge "${timeout_secs}" ]; then
      kill "${cmd_pid}" 2>/dev/null || true
      wait "${cmd_pid}" 2>/dev/null || true
      return 124
    fi
    sleep 1
    waited=$((waited + 1))
  done
  local rc=0
  wait "${cmd_pid}" || rc=$?
  return "${rc}"
}

# Fail-fast provider preflight: prove the CLI and pinned role configurations
# actually round-trip before spending real tokens on `dart test`.
run_preflight() {
  local exe login_hint
  case "${PROVIDER}" in
    codex)
      exe="codex"
      login_hint="run \`codex login\`"
      ;;
    claude)
      exe="claude"
      login_hint="run \`claude auth login\`"
      ;;
    *)
      echo "Preflight: no preflight available for provider '${PROVIDER}', skipping."
      return 0
      ;;
  esac

  if ! command -v "${exe}" >/dev/null 2>&1; then
    echo "Preflight: '${exe}' not found on PATH — install it and log in (${login_hint})." >&2
    exit 1
  fi

  local version_output
  version_output="$("${exe}" --version 2>&1)" || {
    echo "Preflight: '${exe} --version' exited non-zero:" >&2
    echo "${version_output}" >&2
    exit 1
  }

  # Codex runs its bundled tools (e.g. `rg`) next to the real binary. Running each one is the check: a tool macOS
  # blocks, or one left non-executable, fails here instead of silently breaking agent turns. The quarantine mark
  # Homebrew adds on every cask upgrade is not checked, because OpenAI signs these tools and they run with it.
  if [ "${PROVIDER}" = "codex" ]; then
    local resolved tool_dir tool tool_output
    resolved="$(readlink -f "$(command -v codex)" 2>/dev/null || command -v codex)"
    tool_dir="$(dirname "${resolved}")/../codex-path"
    if [ -d "${tool_dir}" ]; then
      for tool in "${tool_dir}"/*; do
        [ -f "${tool}" ] || continue
        tool_output="$("${tool}" --version 2>&1)" || {
          echo "Preflight: bundled codex tool does not run: ${tool}" >&2
          echo "${tool_output}" >&2
          echo "  Fix: brew reinstall --cask codex; if macOS blocks it: xattr -d com.apple.quarantine \"${tool}\"" >&2
          exit 1
        }
      done
    fi
  fi

  if [ "${PROVIDER}" = "codex" ]; then
    run_model_preflight "planner" "${PLANNER_MODEL}" "${PLANNER_EFFORT}" "DARTCLAW_TEST_PLANNER_MODEL" "${login_hint}"
    run_model_preflight "executor" "${EXECUTOR_MODEL}" "" "DARTCLAW_TEST_EXECUTOR_MODEL" "${login_hint}"
    if [ "${WORKFLOW_MODEL}" != "${EXECUTOR_MODEL}" ]; then
      if [ "${WORKFLOW_MODEL}" != "${PLANNER_MODEL}" ] || [ -n "${PLANNER_EFFORT}" ]; then
        run_model_preflight "workflow" "${WORKFLOW_MODEL}" "" "DARTCLAW_TEST_WORKFLOW_MODEL" "${login_hint}"
      fi
    fi
    if [ "${REVIEWER_MODEL}" != "${EXECUTOR_MODEL}" ]; then
      if [ "${REVIEWER_MODEL}" != "${PLANNER_MODEL}" ] || [ -n "${PLANNER_EFFORT}" ]; then
        run_model_preflight "reviewer" "${REVIEWER_MODEL}" "" "DARTCLAW_TEST_REVIEWER_MODEL" "${login_hint}"
      fi
    fi
  else
    run_model_preflight "executor" "${EXECUTOR_MODEL}" "" "DARTCLAW_TEST_EXECUTOR_MODEL" "${login_hint}"
  fi

  echo "Preflight OK: ${version_output}; pinned role-model round-trips passed."
}

run_model_preflight() {
  local role="$1" model="$2" effort="$3" override_var="$4" login_hint="$5"
  local preflight_log cmd rc=0
  local -a roundtrip_cmd
  preflight_log="${LOG_DIR}/workflow-live-preflight-${LOG_LABEL}-${role}-$(date '+%Y%m%d-%H%M%S').log"

  if [ "${PROVIDER}" = "codex" ]; then
    roundtrip_cmd=(
      codex exec --json --skip-git-repo-check --ephemeral --sandbox read-only
      -c approval_policy="never"
    )
    if [ -n "${effort}" ]; then
      roundtrip_cmd+=(-c model_reasoning_effort="${effort}")
    fi
    roundtrip_cmd+=(--model "${model}" 'Reply with exactly: OK')
  else
    roundtrip_cmd=(claude -p --model "${model}" 'Reply with exactly: OK')
  fi

  printf -v cmd '%q ' "${roundtrip_cmd[@]}"
  run_with_timeout 120 "${preflight_log}" "${roundtrip_cmd[@]}" || rc=$?
  if [ "${rc}" -eq 0 ]; then
    echo "Preflight ${role} OK: model ${model}${effort:+, effort ${effort}}."
    return 0
  fi

  echo >&2
  echo "Preflight ${role} round-trip FAILED." >&2
  echo "  Command: ${cmd}" >&2
  if [ "${rc}" -eq 124 ]; then
    echo "  Result: timed out after 120s" >&2
  else
    echo "  Result: exit code ${rc}" >&2
  fi
  echo "  Log: ${preflight_log}" >&2
  echo "  Last output:" >&2
  tail -n 20 "${preflight_log}" 2>/dev/null | sed 's/^/    /' >&2 || true
  echo "  Likely causes:" >&2
  echo "    - provider not logged in (${login_hint})" >&2
  echo "    - configured model not supported by the installed CLI — upgrade the CLI or set ${override_var}" >&2
  if [ "${PROVIDER}" = "codex" ]; then
    echo "    - quarantined bundled tools (xattr -d com.apple.quarantine <path>)" >&2
  fi
  exit 1
}

if [ "${SKIP_PREFLIGHT}" -eq 0 ]; then
  run_preflight
else
  echo "Skipping provider preflight (--skip-preflight)."
fi

CMD=(dart test --run-skipped -j 1 --reporter=expanded)
if [ "${MODE}" = "e2e" ]; then
  CMD+=(-t live-e2e)
else
  CMD+=(-t integration)
fi
if [ "${SKIP_E2E}" -eq 1 ]; then
  CMD+=(-x live-e2e)
fi
CMD+=("${FILES[@]}")
if [ -n "${NAME_FILTER}" ]; then
  CMD+=(--name "${NAME_FILTER}")
fi
if [ "${#EXTRA_ARGS[@]}" -gt 0 ]; then
  CMD+=("${EXTRA_ARGS[@]}")
fi

echo "Running live workflow integration (${LOG_LABEL})..."
echo "Log: ${LOG_FILE}"
printf 'Command:'
printf ' %q' "${CMD[@]}"
printf '\n'

set +e
set -o pipefail
"${CMD[@]}" 2>&1 | tee "${LOG_FILE}"
STATUS=$?
set +o pipefail
set -e

summarize_log() {
  local warning_count cleanup_count large_token_count
  warning_count="$(grep -c 'WARNING:' "${LOG_FILE}" || true)"
  cleanup_count="$(grep -Ec 'not a working tree|branch .* not found' "${LOG_FILE}" || true)"
  large_token_count="$(grep -Ec 'turn [0-9]+ completed \(\+[0-9]{7,} tokens' "${LOG_FILE}" || true)"

  echo
  echo "Live integration log summary:"
  echo "  warnings: ${warning_count}"
  echo "  cleanup warnings: ${cleanup_count}"
  echo "  large token-count lines: ${large_token_count}"

  if [ "${warning_count}" != "0" ]; then
    echo
    echo "Warning excerpts:"
    grep -n 'WARNING:' "${LOG_FILE}" | head -n 30 || true
  fi

  if [ "${cleanup_count}" != "0" ]; then
    echo
    echo "Cleanup warning excerpts:"
    grep -En 'not a working tree|branch .* not found' "${LOG_FILE}" | head -n 30 || true
  fi

  if [ "${large_token_count}" != "0" ]; then
    echo
    echo "Large token-count excerpts:"
    grep -En 'turn [0-9]+ completed \(\+[0-9]{7,} tokens' "${LOG_FILE}" | head -n 30 || true
  fi

  echo
  grep -E 'All tests passed|Some tests failed|No tests ran' "${LOG_FILE}" | tail -n 5 || true
}

summarize_log

exit "${STATUS}"
