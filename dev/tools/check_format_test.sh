#!/usr/bin/env bash
set -euo pipefail

checker="$(cd "$(dirname "$0")" && pwd)/check_format.dart"
fixture="$(mktemp -d)"
trap 'rm -rf -- "$fixture"' EXIT
cd "$fixture"
mkdir -p 'packages/new member/lib/src/deep' .hidden
for file in root.dart 'packages/new member/lib/src/deep/example.g.dart' .hidden/skip.dart .skip.dart; do
  echo 'void main(){}' > "$file"
done
ln -s .hidden linked

# Compare with the SDK's recursive walk, including generated and untracked files.
if dart format --line-length=120 --output=none --set-exit-if-changed . > serial; then
  echo 'The fixture must contain formatting drift.' >&2
  exit 1
fi
if dart "$checker" > parallel; then
  echo 'The parallel check accepted formatting drift.' >&2
  exit 1
fi
for run in serial parallel; do
  grep '^Changed ' "$run" | sed 's|^Changed \./|Changed |' | sort > "$run.files"
done
diff -u serial.files parallel.files
grep -qx 'void main(){}' root.dart
dart format --line-length=120 . > /dev/null
dart "$checker" > /dev/null
echo 'check_format_test: PASS'
