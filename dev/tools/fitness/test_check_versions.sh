#!/usr/bin/env bash
# Regression test for the plugin version pins in check_versions.sh.
#
# Builds a synthetic tree whose pins all match, then drifts one plugin pin per
# case. The script is copied in, so its repo-root resolution runs against the tree.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$SCRIPT_DIR/../check_versions.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# $1 = root, $2 = the plugin entry's version line ('' omits it), $3 = optional top-level version line
write_marketplace() {
  mkdir -p "$1/.claude-plugin"
  cat > "$1/.claude-plugin/marketplace.json" <<JSON
{
  "name": "dartclaw",
$3
  "description": "DartClaw",
  "owner": {
    "name": "DartClaw"
  },
  "plugins": [
    {
      "name": "dartclaw",
      "source": "./plugin",
$2
      "description": "The skills DartClaw's workflows run"
    }
  ]
}
JSON
}

# $1 = manifest path, $2 = version
write_plugin() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<JSON
{
  "name": "dartclaw",
  "version": "$2",
  "description": "The skills DartClaw's workflows run"
}
JSON
}

# $1 = root
make_tree() {
  local root="$1" pkg formula
  mkdir -p "$root/dev/tools" "$root/packages/dartclaw_runtime/lib/src" "$root/package/homebrew" "$root/package/scoop"
  cp "$SCRIPT" "$root/dev/tools/check_versions.sh"
  for pkg in dartclaw dartclaw_acp dartclaw_bridge dartclaw_client dartclaw_core dartclaw_search \
    dartclaw_kernel dartclaw_testing dartclaw_whatsapp dartclaw_signal dartclaw_slack \
    dartclaw_google_chat dartclaw_runtime dartclaw_workflow; do
    mkdir -p "$root/packages/$pkg"
    printf 'name: %s\nversion: 0.32.0\n' "$pkg" > "$root/packages/$pkg/pubspec.yaml"
  done
  mkdir -p "$root/apps/dartclaw_cli"
  printf 'name: dartclaw_cli\nversion: 0.32.0\n' > "$root/apps/dartclaw_cli/pubspec.yaml"
  printf "const dartclawVersion = '0.32.0';\n" > "$root/packages/dartclaw_runtime/lib/src/version.dart"
  for formula in dartclaw dartclaw-workflow; do
    printf 'class Formula\n  version "0.32.0"\nend\n' > "$root/package/homebrew/$formula.rb"
    printf '{\n  "version": "0.32.0",\n  "url": "https://example.invalid/download/v0.32.0/%s-v0.32.0-windows-x64.zip"\n}\n' \
      "$formula" > "$root/package/scoop/$formula.json"
  done
  printf '# Changelog\n\n## [0.32.0] - 2026-12-25\n' > "$root/CHANGELOG.md"
  write_marketplace "$root" '      "version": "0.32.0",' ''
  write_plugin "$root/plugin/.claude-plugin/plugin.json" 0.32.0
  write_plugin "$root/plugin/.codex-plugin/plugin.json" 0.32.0
}

# $1 = case name, $2 = the exact MISMATCH line the output must carry
expect_mismatch() {
  if bash "$WORK/$1/dev/tools/check_versions.sh" > "$WORK/$1.out" 2>&1; then
    echo "FAIL: $1 passed with a drifted plugin pin" >&2
    exit 1
  fi
  if ! grep -qxF "$2" "$WORK/$1.out"; then
    echo "FAIL: $1 did not print: $2" >&2
    cat "$WORK/$1.out" >&2
    exit 1
  fi
}

make_tree "$WORK/matching"
if ! bash "$WORK/matching/dev/tools/check_versions.sh" > "$WORK/matching.out" 2>&1; then
  cat "$WORK/matching.out" >&2
  echo "FAIL: matching tree was rejected" >&2
  exit 1
fi
for file in .claude-plugin/marketplace.json plugin/.claude-plugin/plugin.json plugin/.codex-plugin/plugin.json; do
  if ! grep -qxF "  OK: $file @ 0.32.0" "$WORK/matching.out"; then
    cat "$WORK/matching.out" >&2
    echo "FAIL: matching tree did not list $file as OK" >&2
    exit 1
  fi
done

make_tree "$WORK/marketplace-drift"
write_marketplace "$WORK/marketplace-drift" '      "version": "0.31.0",' ''
expect_mismatch marketplace-drift \
  'MISMATCH: .claude-plugin/marketplace.json has version 0.31.0 (expected 0.32.0)'

make_tree "$WORK/claude-drift"
write_plugin "$WORK/claude-drift/plugin/.claude-plugin/plugin.json" 0.31.0
expect_mismatch claude-drift \
  'MISMATCH: plugin/.claude-plugin/plugin.json has version 0.31.0 (expected 0.32.0)'

make_tree "$WORK/codex-drift"
write_plugin "$WORK/codex-drift/plugin/.codex-plugin/plugin.json" 0.31.0
expect_mismatch codex-drift \
  'MISMATCH: plugin/.codex-plugin/plugin.json has version 0.31.0 (expected 0.32.0)'

# The top-level version matches the pin, so a parse that read it would pass.
make_tree "$WORK/marketplace-missing"
write_marketplace "$WORK/marketplace-missing" '' '  "version": "0.32.0",'
expect_mismatch marketplace-missing \
  'MISMATCH: unable to read version from .claude-plugin/marketplace.json'

make_tree "$WORK/codex-missing"
printf '{\n  "name": "dartclaw"\n}\n' > "$WORK/codex-missing/plugin/.codex-plugin/plugin.json"
expect_mismatch codex-missing \
  'MISMATCH: unable to read version from plugin/.codex-plugin/plugin.json'

echo "OK: check_versions pins the marketplace entry and both plugin manifests; a drifted or unreadable pin fails naming its file and both versions"
