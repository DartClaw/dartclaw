# Source once per test runner. A failed Dart process can leave compiler output behind.
test_parent="${TMPDIR:-/tmp}"
test_scratch="$(mktemp -d "${test_parent%/}/dc.XXXXXXXX")"
export TMPDIR="$test_scratch"
test_pid=""

cleanup_test_scratch() {
  if [[ -n "$test_pid" ]]; then
    kill -TERM "$test_pid" 2>/dev/null || true
    wait "$test_pid" || true
  fi
  rm -rf -- "$test_scratch"
}
trap cleanup_test_scratch EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

run_dart_tests() {
  local directory="$1" status=0
  shift
  # Bash defers signal traps for a foreground command. wait lets us stop Dart first.
  (cd "$directory" && exec dart test "$@") &
  test_pid=$!
  wait "$test_pid" || status=$?
  test_pid=""
  return "$status"
}
