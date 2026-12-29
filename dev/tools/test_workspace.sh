#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT_DIR"

if [[ $# -gt 0 && ( $# -ne 1 || $1 != --separate-fitness ) ]]; then
  echo "Usage: $0 [--separate-fitness]" >&2
  exit 2
fi

source "$ROOT_DIR/dev/tools/test_scratch.sh"

# Process substitution on the loop would swallow a failed pub command and run a partial list.
package_paths="$(dart pub workspace list | awk 'NR > 1 && $2 != "./" { print $2 }')"
if [[ -z "$package_paths" ]]; then
  echo "No workspace members discovered" >&2
  exit 1
fi

# A git worktree is a clean checkout with no gitignored files, so the generated
# libraries lib/ imports are absent there. Idempotent and ~1s.
echo "==> Generating embedded assets"
dart run dev/tools/embed_assets.dart

echo "==> Testing developer tools"
bash dev/tools/check_format_test.sh
bash dev/tools/test_workspace_test.sh
bash dev/tools/parallels_linux_test.sh
bash dev/tools/parallels_windows_test.sh
bash dev/tools/contract_groups_check_test.sh
bash dev/tools/postgres_contract_test.sh
bash dev/testing/profiles/conversation-loop/visual_checks_test.sh
bash dev/tools/fitness/test_run_all_prerequisites.sh
bash dev/tools/fitness/test_check_no_workflow_private_config.sh
bash dev/tools/fitness/test_check_no_framework_coupling.sh

# The opt-in native CLI build rewrites embedded assets. Run it after all readers.
cores="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
members=()
native_cli=""
while IFS= read -r package_path; do
  package_path="${package_path%/}"
  package_path="${package_path#./}"
  if [[ "${1:-}" == --separate-fitness && "$package_path" == dev/fitness ]]; then
    continue
  fi
  [[ -d "$package_path/test" ]] || continue
  if [[ "$package_path" == apps/dartclaw_cli && -n "${DARTCLAW_NATIVE_ARCHIVE_CACHE+x}" ]]; then
    native_cli="$package_path"
  elif (( cores >= 4 )) && [[ "$package_path" == packages/dartclaw_runtime || "$package_path" == apps/dartclaw_cli ]]; then
    echo "==> Starting $package_path"
    jobs=$((cores / 4))
    if [[ "$package_path" == packages/dartclaw_runtime ]]; then jobs=$((cores / 2)); fi
    log="$test_scratch/${package_path##*/}"
    mkdir "$log"
    TMPDIR="$log" start_dart_tests "$package_path" --reporter=failures-only -j "$jobs" > "$log/output" 2>&1
  else
    members+=("$package_path")
  fi
done <<< "$package_paths"

# CLI and kernel suites change the process cwd. Keep one process per member.
status=0
for index in "${!members[@]}"; do
  echo "==> Testing ${members[index]}"
  run_dart_tests "${members[index]}" --reporter=failures-only || { status=$?; break; }
done

for pid in "${!test_pids[@]}"; do
  member="${test_pids[pid]}"
  echo "==> Testing $member"
  wait_for_test "$pid" || status=$?
  cat "$test_scratch/${member##*/}/output"
done
if (( status )); then exit "$status"; fi
if [[ -n "$native_cli" ]]; then
  echo "==> Testing $native_cli"
  run_dart_tests "$native_cli" --reporter=failures-only
fi
