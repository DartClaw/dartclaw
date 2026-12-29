#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mkdir -p "$root/.agent_temp"
fixture="$(mktemp -d "$root/.agent_temp/test-workspace.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/scratch" "$fixture/bin" "$fixture/dev/tools" "$fixture/dev/fitness/test" "$fixture/app/test"
cp "$root/dev/tools/"{test_workspace,test_scratch}.sh "$fixture/dev/tools/"

# The selector owns which members run. The nested developer-tool suites have their own proofs.
printf '#!/bin/sh\nexit 0\n' > "$fixture/bin/bash"
cat > "$fixture/bin/dart" <<'SH'
#!/bin/sh
case "$1" in
  run) exit 0 ;;
  pub)
    printf 'Package Path\nworkspace ./\nfitness dev/fitness/\n'
    [ -z "${DISCOVERY_ERROR:-}" ] || exit 42
    if [ -n "${OVERLAP:-}" ]; then
      printf 'runtime packages/dartclaw_runtime/\ncli apps/dartclaw_cli/\n'
    else
      printf 'app app/\n'
    fi
    ;;
  test)
    case "$TMPDIR" in *//*) echo "Double slash in TMPDIR" >&2; exit 1 ;; esac
    member=${PWD##*/}
    echo "$member" >> "$WORKSPACE_TEST_MEMBERS"
    if [ "${OVERLAP:-}" = native ]; then
      if [ "$member" = dartclaw_runtime ]; then
        sleep 0.1
        touch "$WORKSPACE_TEST_MEMBERS.finished"
      else
        test -f "$WORKSPACE_TEST_MEMBERS.finished" || exit 40
      fi
      exit 0
    fi
    if [ -n "${OVERLAP:-}" ]; then
      trap 'echo "$member" >> "$WORKSPACE_TEST_MEMBERS.stopped"; exit 143' TERM
      echo "$TMPDIR" > "$WORKSPACE_TEST_MEMBERS.$member"
      for i in 1 2 3 4 5 6 7 8 9 10; do
        if [ -s "$WORKSPACE_TEST_MEMBERS.dartclaw_cli" ] && [ -s "$WORKSPACE_TEST_MEMBERS.dartclaw_runtime" ]; then
          if [ "$OVERLAP" = interrupt ]; then
            if [ "$member" = dartclaw_cli ]; then kill -TERM "$PPID"; fi
          elif [ "$OVERLAP" = "$member" ] || [ "$OVERLAP" = both ]; then
            echo "$member failed" >&2
            exit 38
          else
            exit 0
          fi
        fi
        sleep 0.1
      done
      exit 39
    fi
    mkdir -p "$TMPDIR/dart_test.kernel.orphan"
    echo partial > "$TMPDIR/dart_test.kernel.orphan/test.dart.dill"
    [ -z "${MEMBER_ERROR:-}" ] || exit 37
    if [ -n "${INTERRUPT:-}" ]; then
      trap 'echo stopped > "$WORKSPACE_TEST_MEMBERS.stopped"; exit 143' TERM
      kill -TERM "$PPID"
      # Bound the regression case where the wrapper defers TERM until Dart exits.
      for i in 1 2 3 4 5 6 7 8 9 10; do sleep 0.1; done
      exit 1
    fi
    ;;
  *) exit 1 ;;
esac
SH
chmod +x "$fixture/bin/bash" "$fixture/bin/dart"
export TMPDIR="$fixture/scratch/"
touch "$TMPDIR/other-run"
unset DARTCLAW_NATIVE_ARCHIVE_CACHE
export PATH="$fixture/bin:$PATH" WORKSPACE_TEST_MEMBERS="$fixture/members"

expect_run() {
  local expected_status="$1" expected_members="$2" status=0
  shift 2
  : > "$WORKSPACE_TEST_MEMBERS"
  : > "$WORKSPACE_TEST_MEMBERS.dartclaw_cli"
  : > "$WORKSPACE_TEST_MEMBERS.dartclaw_runtime"
  : > "$WORKSPACE_TEST_MEMBERS.stopped"
  "$BASH" "$fixture/dev/tools/test_workspace.sh" "$@" > "$fixture/output" 2>&1 || status=$?
  if [[ ! -f "$TMPDIR/other-run" || -n "$(find "$TMPDIR" -mindepth 1 ! -name other-run -print)" ]]; then
    echo "The runner leaked test files or removed another run's files (status $status)." >&2
    exit 1
  fi
  if [[ "$status" != "$expected_status" || "$(sort "$WORKSPACE_TEST_MEMBERS")" != "$expected_members" ]]; then
    cat "$fixture/output" "$WORKSPACE_TEST_MEMBERS" >&2
    echo "Expected exit $expected_status and members [$expected_members], got exit $status" >&2
    exit 1
  fi
}

expect_run 0 $'app\nfitness'
expect_run 0 app --separate-fitness
expect_run 2 '' --unknown
DISCOVERY_ERROR=1 expect_run 42 ''
MEMBER_ERROR=1 expect_run 37 fitness
INTERRUPT=1 expect_run 143 fitness
if [[ ! -s "$WORKSPACE_TEST_MEMBERS.stopped" ]]; then
  echo 'The runner did not forward TERM to the active test.' >&2
  exit 1
fi
mkdir -p "$fixture/packages/dartclaw_runtime/test" "$fixture/apps/dartclaw_cli/test"
printf '#!/bin/sh\necho 12\n' > "$fixture/bin/getconf"
chmod +x "$fixture/bin/getconf"
both=$'dartclaw_cli\ndartclaw_runtime'
OVERLAP=ok expect_run 0 "$both" --separate-fitness
if cmp -s "$WORKSPACE_TEST_MEMBERS.dartclaw_cli" "$WORKSPACE_TEST_MEMBERS.dartclaw_runtime"; then
  echo 'Concurrent members shared a temporary directory.' >&2
  exit 1
fi
OVERLAP=dartclaw_cli expect_run 38 "$both" --separate-fitness
OVERLAP=dartclaw_runtime expect_run 38 "$both" --separate-fitness
OVERLAP=both expect_run 38 "$both" --separate-fitness
grep -qx 'dartclaw_runtime failed' "$fixture/output"
grep -qx 'dartclaw_cli failed' "$fixture/output"
OVERLAP=interrupt expect_run 143 "$both" --separate-fitness
if [[ "$(sort "$WORKSPACE_TEST_MEMBERS.stopped")" != "$both" ]]; then
  echo 'Both concurrent members must stop on TERM.' >&2
  exit 1
fi
OVERLAP=native DARTCLAW_NATIVE_ARCHIVE_CACHE="$fixture/cache" expect_run 0 "$both" --separate-fitness
echo 'test_workspace_test: PASS'
