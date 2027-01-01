#!/usr/bin/env bash
set -euo pipefail

root_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mkdir -p "$root_dir/.agent_temp"
fixture="$(mktemp -d "$root_dir/.agent_temp/postgres-contract-test.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/bin" "$fixture/dev/tools" "$fixture/packages/dartclaw_core" \
  "$fixture/packages/dartclaw_runtime" "$fixture/apps/dartclaw_cli"
cp "$root_dir/dev/tools/"{postgres_contract,test_scratch}.sh "$fixture/dev/tools/"

cat > "$fixture/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "docker $*" >> "$POSTGRES_TEST_LOG"
case "$1" in
  info) exit "${POSTGRES_TEST_DOCKER_EXIT:-0}" ;;
  run) echo "test-container-$(rg -c '^docker run ' "$POSTGRES_TEST_LOG")" ;;
  port) echo "127.0.0.1:4915${2##*-}" ;;
  exec)
    if [[ "$*" == *pg_isready* ]]; then
      exit "${POSTGRES_TEST_READY_EXIT:-0}"
    fi
    if [[ "${POSTGRES_TEST_INTERRUPT:-}" == 1 ]]; then
      kill -TERM "$PPID"
    fi
    exit "${POSTGRES_TEST_PROVISION_EXIT:-0}"
    ;;
  rm|logs) ;;
  *) exit 99 ;;
esac
EOF
cat > "$fixture/bin/dart" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
mkdir -p "$TMPDIR/dart_test.kernel.orphan"
for arg in "$@"; do
  if [[ "$arg" == *_test.dart ]]; then
    if [[ "$arg" != /* ]]; then arg="$PWD/$arg"; fi
    echo "$DARTCLAW_TEST_SEARCH_BACKEND $arg" >> "$POSTGRES_TEST_LOG.files"
  elif [[ "$arg" == --file-reporter=json:* ]]; then
    echo partial > "${arg#--file-reporter=json:}"
  fi
done
echo "dart $* URL=${DARTCLAW_TEST_POSTGRES_URL:-}" >> "$POSTGRES_TEST_LOG"
if [[ "$*" == *postgres_backend_contract_test.dart* ]]; then
  exit "${POSTGRES_TEST_CORE_EXIT:-${POSTGRES_TEST_DART_EXIT:-0}}"
fi
exit "${POSTGRES_TEST_DART_EXIT:-0}"
EOF
cat > "$fixture/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$fixture/bin/docker" "$fixture/bin/dart" "$fixture/bin/sleep"
export PATH="$fixture/bin:$PATH"
export POSTGRES_TEST_LOG="$fixture/commands.log"
export TMPDIR="$fixture/scratch"
mkdir "$TMPDIR"
check_cleanup() {
  if [[ -n "$(find "$TMPDIR" -mindepth 1 -print)" || -e "$fixture/build/postgres-contract/postgres.json" ]]; then
    echo "PostgreSQL check left temporary files behind." >&2
    exit 1
  fi
}
unset DARTCLAW_TEST_POSTGRES_URL DARTCLAW_TEST_POSTGRES_PLAIN_URL DARTCLAW_TEST_PGVECTOR_URL

bash "$fixture/dev/tools/postgres_contract.sh" > "$fixture/output" 2>&1
check_cleanup
if [[ "$(rg -c 'docker run .*127.0.0.1::5432' "$POSTGRES_TEST_LOG")" != 5 ]]; then
  echo 'The contract must isolate core, runtime, CLI, recovery and pgvector.' >&2
  exit 1
fi
rg -q 'postgres:14@sha256:' "$POSTGRES_TEST_LOG"
rg -q 'pgvector/pgvector:pg14@sha256:' "$POSTGRES_TEST_LOG"
rg -q 'CREATE EXTENSION vector' "$POSTGRES_TEST_LOG"
rg -q '^dart test .*postgres_backend_contract_test.dart .*URL=.*:49151/' "$POSTGRES_TEST_LOG"
rg -q '^dart test .*postgres_serve_run_probe_test.dart .*URL=.*:49152/' "$POSTGRES_TEST_LOG"
rg -q '^dart test .*operator_recovery_postgres_live_test.dart .*URL=.*:49151/' "$POSTGRES_TEST_LOG"
rg -q '^dart test .*server_storage_cutover_postgres_live_test.dart .*URL=.*:49153/' "$POSTGRES_TEST_LOG"
rg -q '^dart test .*harness_corrections_integration_test.dart .*URL=.*:49154/' "$POSTGRES_TEST_LOG"
rg -q '^dart test .*postgres_schema_gate_vector_live_test.dart .*URL=.*:49155/' "$POSTGRES_TEST_LOG"
rg -q 'URL=postgres://postgres:PostgresFixturePasswordX9@127.0.0.1:49152/dartclaw_test\?sslmode=disable' "$POSTGRES_TEST_LOG"
for id in 1 2 3 4 5; do
  rg -q "docker rm -f -v .*test-container-$id" "$POSTGRES_TEST_LOG"
done
rg -q 'docker rm -f -v test-container' "$POSTGRES_TEST_LOG"
rg -q 'including managed research, rebuild, and temporary retention' "$fixture/output"

sort "$POSTGRES_TEST_LOG.files" > "$fixture/docker.files"
: > "$POSTGRES_TEST_LOG.files"
: > "$POSTGRES_TEST_LOG"
DARTCLAW_TEST_POSTGRES_PLAIN_URL='postgres://plain.invalid/test' \
  DARTCLAW_TEST_PGVECTOR_URL='postgres://vector.invalid/test' \
  bash "$fixture/dev/tools/postgres_contract.sh" > "$fixture/output" 2>&1
check_cleanup
if rg -q '^docker ' "$POSTGRES_TEST_LOG"; then
  echo 'A supplied database must not start or remove containers.' >&2
  exit 1
fi
rg -q 'URL=postgres://plain.invalid/test' "$POSTGRES_TEST_LOG"
rg -q 'URL=postgres://vector.invalid/test' "$POSTGRES_TEST_LOG"
# Compare every path per search mode, including files exercised in both.
sort "$POSTGRES_TEST_LOG.files" > "$fixture/supplied.files"
diff -u "$fixture/docker.files" "$fixture/supplied.files"
for endpoint in plain vector; do
  tests="$(rg "^dart test .*URL=postgres://$endpoint.invalid/test" "$POSTGRES_TEST_LOG")"
  if [[ "$tests" == *$'\n'* || "$tests" != *--concurrency=1* ]]; then
    echo "$endpoint must run in one serial invocation" >&2
    exit 1
  fi
  for package in packages/dartclaw_core packages/dartclaw_runtime apps/dartclaw_cli; do
    if [[ "$tests" != *"$package/test/"* ]]; then
      echo "$endpoint missing $package" >&2
      exit 1
    fi
  done
done

expect_failure() {
  local code="$1"
  local variable="$2"
  local value="$3"
  : > "$POSTGRES_TEST_LOG"
  local actual=0
  env "$variable=$value" bash "$fixture/dev/tools/postgres_contract.sh" > "$fixture/output" 2>&1 || actual=$?
  check_cleanup
  if [[ "$actual" != "$code" ]]; then
    cat "$fixture/output" >&2
    echo "Expected exit $code, got $actual" >&2
    exit 1
  fi
}

expect_failure 2 POSTGRES_TEST_DOCKER_EXIT 1
rg -q 'Start Docker, or set DARTCLAW_TEST_POSTGRES_PLAIN_URL and DARTCLAW_TEST_PGVECTOR_URL' "$fixture/output"
if rg -q '^dart |docker run |docker rm ' "$POSTGRES_TEST_LOG"; then
  echo 'An unavailable Docker engine must stop before provisioning or testing.' >&2
  exit 1
fi

expect_failure 2 POSTGRES_TEST_READY_EXIT 1
rg -q 'did not become ready' "$fixture/output"
rg -q 'docker rm -f -v test-container' "$POSTGRES_TEST_LOG"
if [[ "$(rg -c pg_isready "$POSTGRES_TEST_LOG")" != 60 ]]; then
  echo 'Database readiness must have a bounded number of attempts.' >&2
  exit 1
fi

expect_failure 7 POSTGRES_TEST_PROVISION_EXIT 7
rg -q 'docker rm -f -v test-container' "$POSTGRES_TEST_LOG"
if rg -q 'postgres_schema_gate_vector_live_test.dart' "$POSTGRES_TEST_LOG"; then
  echo 'Failed pgvector provisioning must not run vector tests.' >&2
  exit 1
fi

expect_failure 9 POSTGRES_TEST_DART_EXIT 9
rg -q 'docker rm -f -v test-container' "$POSTGRES_TEST_LOG"

expect_failure 8 POSTGRES_TEST_CORE_EXIT 8
rg -q 'docker rm -f -v test-container-1 test-container-2 test-container-3 test-container-4' "$POSTGRES_TEST_LOG"
if rg -q 'pgvector/pgvector' "$POSTGRES_TEST_LOG"; then
  echo 'A failed background contract must block the vector phase.' >&2
  exit 1
fi

expect_failure 143 POSTGRES_TEST_INTERRUPT 1
rg -q 'docker rm -f -v test-container' "$POSTGRES_TEST_LOG"

echo 'postgres_contract_test: PASS'
