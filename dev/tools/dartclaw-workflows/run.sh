#!/usr/bin/env bash
# Runs workflows on this checkout with a DartClaw built from it, without a server. See README.md.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
Usage: run.sh <workflow> <plan, story or review target> [--worktree] [workflow run options]
       run.sh workflow <list|show|validate|runs|status|resume|...> [options]

  run.sh implement-plan dev/specs/<version>
  run.sh implement-plan-multi-agent dev/specs/<version>/s01-<slug>.md
  run.sh multi-agent-review 'the changes on this branch versus main'

A run works on the current branch and pushes nothing. --worktree follows the
workflow's own git strategy instead: separate worktrees, and publishing.
USAGE
  exit 64
}

if [ "${1:-}" != workflow ]; then
  if [ $# -lt 2 ] || [[ "$1" == -* || "$2" == -* ]]; then usage; fi
  name="$1" target="$2"
  shift 2
  case "$name" in
    implement-plan*) variable=FEATURE ;;
    *) variable=TARGET ;;
  esac
  command=(workflow run --standalone "$name" -v "$variable=$target")
  placement=--inline
  for arg in "$@"; do
    if [ "$arg" = --worktree ]; then placement=; else command+=("$arg"); fi
  done
  set -- "${command[@]}" $placement
fi

cd "$(dirname "$0")/../../.."
root="$PWD"
cache="$root/.agent_temp/dartclaw-workflows"

# Names the build after its inputs, uncommitted and untracked files included. A workflow that edits this
# checkout, or a second run.sh, then gets a new build and never replaces the binary of a run in progress.
build_key() {
  local index
  set -e # a command substitution does not inherit it
  index="$(mktemp -d)"
  GIT_INDEX_FILE="$index/index" git add -- \
    apps packages pubspec.yaml pubspec.lock plugin/skills dev/design-system dev/tools/embed_assets.dart
  { GIT_INDEX_FILE="$index/index" git write-tree; dart --version 2>&1; } | git hash-object --stdin
  rm -rf "$index"
}

bundle="$cache/dartclaw-$(build_key)"
if [ ! -x "$bundle/bin/dartclaw" ]; then
  echo "[run.sh] building DartClaw from this checkout..." >&2
  staged="$bundle.tmp.$$"
  {
    dart pub get --enforce-lockfile
    dart run dev/tools/embed_assets.dart
    (cd apps/dartclaw_cli && dart build cli -t bin/dartclaw.dart -o "$staged")
  } >&2
  [ -x "$bundle/bin/dartclaw" ] || mv "$staged/bundle" "$bundle"
  rm -rf "$staged"
fi
touch "$bundle"
find "$cache" -mindepth 1 -maxdepth 1 -mtime +14 -exec rm -rf {} +

exec "$bundle/bin/dartclaw" --config "$root/.dartclaw/dartclaw.yaml" "$@"
