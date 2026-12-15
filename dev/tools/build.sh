#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
VERSION_FILE="$ROOT_DIR/packages/dartclaw_runtime/lib/src/version.dart"
TARGET="${DARTCLAW_RELEASE_TARGET:-}"
SKIP_COMPILE="${DARTCLAW_BUILD_SKIP_COMPILE:-}"
NATIVE_MANIFEST="${DARTCLAW_NATIVE_MANIFEST:-$ROOT_DIR/dev/config/native_artifacts.json}"
NATIVE_CACHE="${DARTCLAW_NATIVE_ARCHIVE_CACHE:-$ROOT_DIR/.agent_temp/native-cache}"
NATIVE_ALLOW_DOWNLOAD="${DARTCLAW_NATIVE_ALLOW_DOWNLOAD:-}"

stage_root="$(mktemp -d "${TMPDIR:-/tmp}/dartclaw-build.XXXXXX")"
cleanup() {
  rm -rf "$stage_root"
}
trap cleanup EXIT INT TERM

# Run the version sync from a copy outside the workspace: `dart run` inside the
# repo may rewrite shared native-asset metadata, and a concurrently loading
# test-runner VM that reads the file mid-write aborts with "File not formatted
# as yaml". The tool imports only dart:io, so a detached copy runs hook-free.
cp "$ROOT_DIR/dev/tools/sync_version.dart" "$stage_root/"
(cd "$stage_root" && dart sync_version.dart "$ROOT_DIR")

version="$(sed -n "s/.*dartclawVersion = '\([^']*\)'.*/\1/p" "$VERSION_FILE" | head -n1)"
if [[ -z "$version" ]]; then
  echo "Unable to determine dartclawVersion from $VERSION_FILE" >&2
  exit 1
fi

platform_name() {
  case "$(uname -s)" in
    Darwin) echo "macos" ;;
    Linux) echo "linux" ;;
    *) echo "$(uname -s | tr '[:upper:]' '[:lower:]')" ;;
  esac
}

arch_name() {
  case "$(uname -m)" in
    x86_64 | amd64) echo "x64" ;;
    arm64 | aarch64) echo "arm64" ;;
    *) echo "$(uname -m)" ;;
  esac
}

target_os_name() {
  local target="$1"
  echo "${target%-*}"
}

target_arch_name() {
  local target="$1"
  echo "${target##*-}"
}

# Build the release binary with `dart build cli`, which runs the llamadart
# native hook and emits the executable plus its verified native libraries.
# `dart build cli` cannot cross-compile, so each target must be built on a
# native runner for that OS/arch.
compile_binary() {
  local target_os="$1"
  local target_arch="$2"
  local binary_name="$3"
  local entry_point="$4"

  mkdir -p "$BUILD_DIR/bin"

  if [[ -n "$SKIP_COMPILE" ]]; then
    printf '#!/usr/bin/env sh\nprintf "%%s\\n" "%s"\n' "$version" > "$BUILD_DIR/bin/$binary_name"
    chmod 755 "$BUILD_DIR/bin/$binary_name"
    return
  fi

  if [[ "$target_os" != "$(platform_name)" || "$target_arch" != "$(arch_name)" ]]; then
    echo "Target $target_os-$target_arch requires a native $target_os-$target_arch runner" >&2
    exit 1
  fi

  local cli_stage="$stage_root/cli-$binary_name"
  (cd "$native_workspace/apps/dartclaw_cli" && dart build cli -t "bin/$entry_point.dart" -o "$cli_stage")
  cp "$cli_stage/bundle/bin/$entry_point" "$BUILD_DIR/bin/$binary_name"
  if [[ ! -d "$BUILD_DIR/lib" ]]; then
    cp -R "$cli_stage/bundle/lib" "$BUILD_DIR/lib"
  fi
  # From Dart 3.14 on Linux, bin/<name> is the dartcliruntime launcher, which loads ../lib/libdartaot<its basename>.so.
  local snapshot="$cli_stage/bundle/lib/libdartaot$entry_point.so"
  if [[ -f "$snapshot" ]]; then
    cp "$snapshot" "$BUILD_DIR/lib/libdartaot$binary_name.so"
  fi
}

sha256_file() {
  local path="$1"

  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{print $1}'
  else
    sha256sum "$path" | awk '{print $1}'
  fi
}

release_os="$(platform_name)"
release_arch="$(arch_name)"
if [[ -n "$TARGET" ]]; then
  release_os="$(target_os_name "$TARGET")"
  release_arch="$(target_arch_name "$TARGET")"
fi
release_target="$release_os-$release_arch"
prepare_args=(
  --manifest "$NATIVE_MANIFEST"
  --target "$release_target"
  --cache "$NATIVE_CACHE"
  --stage-parent "$stage_root"
  --hook-root-only
)
if [[ "$NATIVE_ALLOW_DOWNLOAD" == "1" ]]; then
  prepare_args+=(--allow-download)
fi
echo "==> Verifying native archive for $release_target"
native_hook_root="$(cd "$ROOT_DIR" && dart run apps/dartclaw_cli/tool/native_artifact_preparation.dart "${prepare_args[@]}")"

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

# The container bridge is embedded as an asset, so it must exist before the
# generator runs. Cross-compiled here rather than baked into the agent image so
# host and bridge always come from the same release (ADR-051).
echo "==> Cross-compiling container bridge"
bash "$ROOT_DIR/dev/tools/build_bridge.sh" --embed

# Generated asset libraries are not committed (lib/ imports them), so emit them
# before compiling or the build fails on a fresh checkout.
echo "==> Generating embedded assets"
dart run "$ROOT_DIR/dev/tools/embed_assets.dart"

if [[ -z "$SKIP_COMPILE" ]]; then
  native_workspace="$stage_root/workspace"
  dart run "$ROOT_DIR/dev/tools/stage_native_build_workspace.dart" \
    --source "$ROOT_DIR" \
    --destination "$native_workspace" \
    --hook-root "$native_hook_root" \
    --manifest "$NATIVE_MANIFEST"
  (cd "$native_workspace" && dart pub get --offline --enforce-lockfile)
fi
: > "$BUILD_DIR/SHA256SUMS.txt"
for binary_name in dartclaw dartclaw-workflow; do
  entry_point="${binary_name//-/_}"
  compile_binary "$release_os" "$release_arch" "$binary_name" "$entry_point"
  platform_stage="$stage_root/platform-$binary_name"
  mkdir -p "$platform_stage/bin"
  printf '%s\n' "$version" > "$platform_stage/VERSION"
  cp "$BUILD_DIR/bin/$binary_name" "$platform_stage/bin/$binary_name"
  platform_entries=(VERSION bin)
  if [[ -d "$BUILD_DIR/lib" ]]; then
    cp -R "$BUILD_DIR/lib" "$platform_stage/lib"
    find "$platform_stage/lib" -name 'libdartaot*.so' ! -name "libdartaot$binary_name.so" -delete
    platform_entries+=(lib)
  fi
  platform_archive="$BUILD_DIR/$binary_name-v${version}-${release_os}-${release_arch}.tar.gz"
  COPYFILE_DISABLE=1 tar --format=ustar --exclude='.DS_Store' --exclude='._*' -C "$platform_stage" -czf "$platform_archive" "${platform_entries[@]}"
  printf '%s  %s\n' "$(sha256_file "$platform_archive")" "$(basename "$platform_archive")" > "$platform_archive.sha256"
  cat "$platform_archive.sha256" >> "$BUILD_DIR/SHA256SUMS.txt"
done
