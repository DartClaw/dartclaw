# Source once per test runner. A failed Dart process can leave compiler output behind.
test_parent="${TMPDIR:-/tmp}"
test_scratch="$(mktemp -d "${test_parent%/}/dc.XXXXXXXX")"
export TMPDIR="$test_scratch"
test_pids=()

cleanup_test_scratch() {
  local pid
  for pid in "${!test_pids[@]}"; do
    kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in "${!test_pids[@]}"; do
    wait "$pid" || true
  done
  rm -rf -- "$test_scratch"
}
trap cleanup_test_scratch EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

start_dart_tests() {
  local directory="$1"
  shift
  # Bash defers signal traps for a foreground command. wait lets us stop Dart first.
  (cd "$directory" && exec dart test "$@") &
  test_pids[$!]="$directory"
}

wait_for_test() {
  local pid="$1" status=0
  wait "$pid" || status=$?
  unset 'test_pids[pid]'
  return "$status"
}

run_dart_tests() {
  start_dart_tests "$@"
  wait_for_test "$!"
}
