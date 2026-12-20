#!/usr/bin/env bash
# Runs the Dart fitness suite.
# Usage: bash dev/tools/run-fitness.sh
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_ROOT"

source "$REPO_ROOT/dev/tools/test_scratch.sh"
run_dart_tests "$REPO_ROOT" --reporter expanded dev/fitness/test/
