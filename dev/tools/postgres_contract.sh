#!/usr/bin/env bash
set -euo pipefail

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
containers=()
plain_image="postgres:14@sha256:816cf7d06ec33116c8f54cf14197085be89f25291686229485ee7d53a785b901"
test_args=(--run-skipped -t integration --reporter=failures-only --concurrency=1)
source "$root_dir/dev/tools/test_scratch.sh"

cleanup() {
  cleanup_test_scratch
  stop_databases
}
trap cleanup EXIT

require_docker() {
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "Start Docker, or set DARTCLAW_TEST_POSTGRES_PLAIN_URL and DARTCLAW_TEST_PGVECTOR_URL to disposable PostgreSQL 14+ databases (see dev/guidelines/TESTING-STRATEGY.md)." >&2
    exit 2
  fi
}

start_database() {
  local image="$1"
  local label="$2"
  echo "==> Starting disposable $label" >&2
  # The application restarts against a live database. No contract restarts
  # the disposable database itself or needs its files after container removal.
  container="$(docker run -d --rm --tmpfs /var/lib/postgresql/data:size=1g \
    -e POSTGRES_PASSWORD=PostgresFixturePasswordX9 -e POSTGRES_DB=dartclaw_test \
    -p 127.0.0.1::5432 "$image")"
  containers+=("$container")
  local ready=false
  for ((attempt = 0; attempt < 60; attempt++)); do
    if docker exec "$container" pg_isready --host 127.0.0.1 --username postgres --dbname dartclaw_test >/dev/null 2>&1; then
      ready=true
      break
    fi
    sleep 1
  done
  if [[ "$ready" != true ]]; then
    echo "PostgreSQL did not become ready within 60 attempts." >&2
    docker logs "$container" >&2
    exit 2
  fi
  local address
  address="$(docker port "$container" 5432/tcp)"
  export DARTCLAW_TEST_POSTGRES_URL="postgres://postgres:PostgresFixturePasswordX9@$address/dartclaw_test?sslmode=disable"
}

stop_databases() {
  if (( ${#containers[@]} )); then
    docker rm -f -v "${containers[@]}" >/dev/null
    containers=()
  fi
}

# These explicit files use isolated fixtures and never change cwd. Share the
# compiler within each lane, keeping database mutations strictly serial.
run_plain_lane() {
  export DARTCLAW_TEST_SEARCH_BACKEND=lexical
  local manifest="$root_dir/packages/dartclaw_core/test/storage/contract/contract_groups.json"
  local postgres_report="$test_scratch/postgres.json"

  local core=(
    packages/dartclaw_core/test/storage/contract/postgres_backend_contract_test.dart
    packages/dartclaw_core/test/storage/postgres_backend_live_test.dart
    packages/dartclaw_core/test/storage/postgres_schema_gate_live_test.dart
    packages/dartclaw_core/test/storage/postgres_provisioner_live_test.dart
    packages/dartclaw_core/test/storage/postgres_interlock_live_test.dart
    packages/dartclaw_core/test/storage/index_reconciler_postgres_live_test.dart
    packages/dartclaw_core/test/search/postgres_fts_index_live_test.dart
    packages/dartclaw_core/test/search/conversation_index_postgres_live_test.dart
    packages/dartclaw_core/test/search/conversation_search_backends_contract_test.dart
    packages/dartclaw_core/test/knowledge/postgres_fact_search_live_test.dart
    packages/dartclaw_core/test/knowledge/evidence_store_postgres_live_test.dart
  )
  local application=(
    packages/dartclaw_runtime/test/runtime/storage_wiring_postgres_live_test.dart
    packages/dartclaw_runtime/test/runtime/storage_wiring_postgres_search_live_test.dart
    packages/dartclaw_runtime/test/runtime/storage_wiring_postgres_interlock_live_test.dart
    packages/dartclaw_runtime/test/integration/postgres_serve_run_probe_test.dart
    packages/dartclaw_runtime/test/integration/team_conversations_acceptance_test.dart
    packages/dartclaw_runtime/test/integration/team_upgrade_postgres_live_test.dart
    packages/dartclaw_runtime/test/integration/prompt_job_run_postgres_live_test.dart
    packages/dartclaw_runtime/test/integration/runs_list_postgres_live_test.dart
    packages/dartclaw_runtime/test/integration/run_metrics_page_postgres_live_test.dart
    packages/dartclaw_runtime/test/task/task_service_review_feedback_postgres_live_test.dart
    packages/dartclaw_runtime/test/task/workflow_gate_feedback_postgres_live_test.dart
    packages/dartclaw_runtime/test/improvement/improvement_signal_reader_postgres_live_test.dart
    packages/dartclaw_runtime/test/improvement/improvement_intake_postgres_live_test.dart
    packages/dartclaw_runtime/test/improvement/improvement_run_completion_postgres_live_test.dart
    packages/dartclaw_runtime/test/improvement/improvement_inbox_postgres_live_test.dart
    packages/dartclaw_runtime/test/integration/improvements_page_postgres_live_test.dart
    packages/dartclaw_runtime/test/mcp/improvement_signals_tool_postgres_live_test.dart
    packages/dartclaw_runtime/test/integration/workspace_memory_postgres_live_test.dart
    packages/dartclaw_runtime/test/integration/knowledge_read_matrix_postgres_live_test.dart
    packages/dartclaw_runtime/test/integration/temporal_research_postgres_live_test.dart
    packages/dartclaw_runtime/test/integration/knowledge_inbox_evidence_postgres_live_test.dart
    packages/dartclaw_runtime/test/integration/slack_history_feed_postgres_live_test.dart
    packages/dartclaw_runtime/test/web/pages/memory_reviews_reversal_test.dart
    apps/dartclaw_cli/test/commands/postgres_sanctioned_clients_live_test.dart
    apps/dartclaw_cli/test/commands/rebuild_index_command_postgres_live_test.dart
    apps/dartclaw_cli/test/commands/feedback/review_feedback_postgres_live_test.dart
    apps/dartclaw_cli/test/commands/run_metrics_postgres_live_test.dart
    apps/dartclaw_cli/test/tool/seed_visual_profile_live_test.dart
  )

  if [[ -n "$plain_url" ]]; then
    echo "==> Using supplied plain PostgreSQL test database"
    export DARTCLAW_TEST_POSTGRES_URL="$plain_url"
    run_dart_tests "$root_dir" "${test_args[@]}" --file-reporter=json:"$postgres_report" "${core[@]}" "${application[@]}"
  else
    # Core exercises provisioning and interlocks. Only overlap it with application
    # tests when we own two independent clusters.
    start_database "$plain_image" "PostgreSQL 14 without optional extensions (core)"
    # Keep the concurrent compilers' .dart_tool/test caches separate.
    start_dart_tests "$root_dir/packages/dartclaw_core" "${test_args[@]}" \
      --file-reporter=json:"$postgres_report" "${core[@]#packages/dartclaw_core/}"
    local core_pid=$!
    start_database "$plain_image" "PostgreSQL 14 without optional extensions (runtime and CLI)"
    run_dart_tests "$root_dir" "${test_args[@]}" "${application[@]}"
    wait_for_test "$core_pid"
  fi

  dart run "$root_dir/dev/tools/contract_groups_check.dart" \
    --manifest "$manifest" --expect shared,postgres --report "$postgres_report"
}

run_vector_lane() {
  export DARTCLAW_TEST_SEARCH_BACKEND=hybrid
  run_dart_tests "$root_dir" "${test_args[@]}" \
    packages/dartclaw_core/test/storage/postgres_schema_gate_vector_live_test.dart \
    packages/dartclaw_core/test/search/postgres_vector_index_live_test.dart \
    packages/dartclaw_runtime/test/runtime/storage_wiring_hybrid_postgres_live_test.dart \
    packages/dartclaw_runtime/test/integration/workspace_memory_postgres_live_test.dart \
    apps/dartclaw_cli/test/commands/rebuild_index_command_postgres_live_test.dart
}

plain_url="${DARTCLAW_TEST_POSTGRES_PLAIN_URL:-${DARTCLAW_TEST_POSTGRES_URL:-}}"
vector_url="${DARTCLAW_TEST_PGVECTOR_URL:-${DARTCLAW_TEST_POSTGRES_URL:-}}"
if [[ -z "$plain_url" || -z "$vector_url" ]]; then
  require_docker
fi

run_plain_lane
stop_databases

if [[ -n "$vector_url" ]]; then
  echo "==> Using supplied pgvector test database"
  export DARTCLAW_TEST_POSTGRES_URL="$vector_url"
else
  start_database \
    "pgvector/pgvector:pg14@sha256:fb27b00a92028f4749bf18f3d31b18fc62510258326486fb8900653ab2701252" \
    "PostgreSQL 14 with pgvector"
  docker exec "$container" psql --host 127.0.0.1 --username postgres --dbname dartclaw_test --set ON_ERROR_STOP=1 \
    --command 'CREATE EXTENSION vector WITH SCHEMA public'
fi
run_vector_lane

echo "PostgreSQL plain and pgvector gates passed, including managed research, rebuild, and temporary retention."
