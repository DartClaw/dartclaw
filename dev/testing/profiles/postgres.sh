#!/usr/bin/env bash

PROFILE_POSTGRES_CONTAINER=""
PROFILE_POSTGRES_RUNTIME=""

# Starts a disposable database unless DARTCLAW_POSTGRES_URL already names one: profile_postgres_start [image]
# An installation owns its database, so call profile_postgres_stop before starting one for the next installation.
profile_postgres_start() {
  local image="${1:-postgres:14@sha256:816cf7d06ec33116c8f54cf14197085be89f25291686229485ee7d53a785b901}"
  if [ -n "${DARTCLAW_POSTGRES_URL:-}" ]; then
    return 0
  fi
  local candidate
  for candidate in docker podman; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" info >/dev/null 2>&1; then
      PROFILE_POSTGRES_RUNTIME="$candidate"
      break
    fi
  done
  if [ -z "$PROFILE_POSTGRES_RUNTIME" ]; then
    echo "Set DARTCLAW_POSTGRES_URL to a dedicated PostgreSQL 14+ database, or start Docker or Podman." >&2
    return 1
  fi

  PROFILE_POSTGRES_CONTAINER="$("$PROFILE_POSTGRES_RUNTIME" run -d --rm \
    -e POSTGRES_PASSWORD=PostgresFixturePasswordX9 \
    -e POSTGRES_DB=dartclaw_profile \
    -p 127.0.0.1::5432 \
    "$image")"
  local ready=false
  for ((attempt = 0; attempt < 60; attempt++)); do
    if "$PROFILE_POSTGRES_RUNTIME" exec "$PROFILE_POSTGRES_CONTAINER" pg_isready --host 127.0.0.1 \
      --username postgres --dbname dartclaw_profile >/dev/null 2>&1; then
      ready=true
      break
    fi
    sleep 1
  done
  if [ "$ready" != true ]; then
    echo "Disposable PostgreSQL did not become ready." >&2
    return 1
  fi
  local address
  address="$("$PROFILE_POSTGRES_RUNTIME" port "$PROFILE_POSTGRES_CONTAINER" 5432/tcp)"
  export DARTCLAW_POSTGRES_URL="postgres://postgres:PostgresFixturePasswordX9@${address}/dartclaw_profile?sslmode=disable"
  echo "Using disposable PostgreSQL for this testing profile: ${DARTCLAW_POSTGRES_URL}" >&2
}

profile_postgres_stop() {
  if [ -n "$PROFILE_POSTGRES_CONTAINER" ]; then
    "$PROFILE_POSTGRES_RUNTIME" rm -f -v "$PROFILE_POSTGRES_CONTAINER" >/dev/null 2>&1 || true
    PROFILE_POSTGRES_CONTAINER=""
    unset DARTCLAW_POSTGRES_URL
  fi
}

# Runs the profile seed tool on a data directory: profile_seed_tool <data-dir> [options...]
profile_seed_tool() {
  local data_dir="$1" repo_root
  repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
  shift
  dart --packages="${repo_root}/.dart_tool/package_config.json" \
    "${repo_root}/apps/dartclaw_cli/tool/seed_visual_profile.dart" \
    --config "${data_dir}/dartclaw.yaml" --data-dir "${data_dir}" "$@"
}

# Creates the installation, then copies the profile's seed files: profile_install <seed-dir> <data-dir>
# A new installation accepts only dartclaw.yaml and credentials/ in its data directory, so everything else must follow
# it. A directory that already holds an installation is left as it is.
# Needs DARTCLAW_POSTGRES_URL, so call profile_postgres_start first.
profile_install() {
  local seed_dir="$1" data_dir="$2"
  if [ -e "${data_dir}/.dartclaw-installation" ]; then
    return 0
  fi
  # Generated asset libraries are gitignored; emit them before running from source.
  dart run "$(dirname "${BASH_SOURCE[0]}")/../../tools/embed_assets.dart" >/dev/null
  [ -e "${data_dir}/dartclaw.yaml" ] || cp "${seed_dir}/dartclaw.yaml" "${data_dir}/dartclaw.yaml"
  profile_seed_tool "${data_dir}" --install-only
  cp -R "${seed_dir}/." "${data_dir}/"
  chmod 600 "${data_dir}/gateway_token" 2>/dev/null || true
}
