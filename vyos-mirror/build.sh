#!/usr/bin/env bash
# build.sh -- build the VyOS ISO from mirrored sources ONLY, never upstream directly.
#
# Two enforcement mechanisms, honestly labeled by strength:
#
#  1. Git-based dependencies (the ~68 package/docker-build/core-os repos in the
#     manifest) -- HARD guarantee. A generated `insteadOf` gitconfig rewrites
#     every upstream scm_url to its local mirrors/<name> working tree, so any
#     unmodified `git clone <upstream-url>` vyos-build's own scripts issue
#     resolves locally. No vyos-build source is patched for this to work.
#
#  2. Non-git artifacts (kernel tarball, driver sources, Docker build-time
#     downloads -- 18 entries) -- BEST-EFFORT guarantee. build.sh serves
#     cache/ over a local HTTP server and rewrites the *stable prefix* of
#     each known download URL to point at it, inside a disposable working
#     copy of the mirrored vyos-build tree. This is text substitution, not a
#     network-level guarantee: if it matches zero occurrences for an entry
#     (upstream script wording changed), that artifact silently falls back
#     to live network access UNLESS --strict is passed, in which case a
#     zero-match is a hard error. Run `build.sh --check` first to see the
#     match report before committing to a multi-hour air-gapped build.
#
# Group 5 (vyos-1x, vyos-cloud-init, vyos-http-api-tools, live-boot, hvinfo,
# vyatta-*, vyos-live-build) and Group 6 (Debian bookworm mirrors) remain
# live packages.vyos.net / deb.debian.org dependencies -- per your explicit
# "mirror source only" scope choice, build.sh does not stand up a local APT
# repo to replace them.
#
# Usage:
#   ./build.sh [--check] [--strict] [--flavor generic] [--arch amd64|arm64|both]

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${HERE}/lib/common.sh"

FLAVOR="generic"
ARCH="both"
MODE="build"
STRICT=0
CACHE_PORT="${VYOS_MIRROR_CACHE_PORT:-8765}"
WORKSPACE="${MIRROR_ROOT}/workspace"

while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE="check"; shift ;;
    --strict) STRICT=1; shift ;;
    --flavor) FLAVOR="$2"; shift 2 ;;
    --arch) ARCH="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--check] [--strict] [--flavor generic] [--arch amd64|arm64|both]"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
done

check_prereqs
require_cmd docker
require_cmd python3

[ -d "${MIRRORS_DIR}/vyos-build/.git" ] || die "mirrors/vyos-build not present -- run ./setup.sh first"

case "$ARCH" in
  amd64|arm64) ARCHES=("$ARCH") ;;
  both) ARCHES=(amd64 arm64) ;;
  *) die "--arch must be amd64, arm64, or both" ;;
esac

log "=== preparing disposable build workspace at ${WORKSPACE} ==="
rm -rf "$WORKSPACE"
mkdir -p "$WORKSPACE"
cp -a "${MIRRORS_DIR}/vyos-build/." "${WORKSPACE}/vyos-build/"

log "=== generating git insteadOf mirror config ==="
GITCONFIG="${MIRROR_ROOT}/.gitconfig-mirror"
generate_insteadof_config "$GITCONFIG"

log "=== rewriting non-git artifact URLs to local cache (best-effort) ==="
zero_match=0
while IFS= read -r entry; do
  name="$(jq -r '.name' <<<"$entry")"
  url="$(jq -r '.url' <<<"$entry")"
  # stable prefix = everything up to and including the last '/', i.e. drop
  # the filename, which is where version/arch interpolation usually lives.
  prefix="${url%/*}/"
  local_prefix="http://mirror-cache:${CACHE_PORT}/${name}/"

  matches="$(grep -rlF -- "$prefix" "${WORKSPACE}/vyos-build" 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$matches" -eq 0 ]; then
    zero_match=$((zero_match + 1))
    log "  ! ${name}: 0 files reference '${prefix}' -- will fall back to live network for this artifact"
    continue
  fi

  grep -rlF -- "$prefix" "${WORKSPACE}/vyos-build" | while IFS= read -r f; do
    sed -i "s#${prefix}#${local_prefix}#g" "$f"
  done
  log "  + ${name}: rewrote ${matches} file(s) (${prefix} -> ${local_prefix})"
done < <(all_artifact_entries)

if [ "$STRICT" -eq 1 ] && [ "$zero_match" -gt 0 ]; then
  die "${zero_match} artifact URL(s) had no match in the mirrored tree (see '!' lines) -- refusing to build under --strict. Drop --strict to allow a live-network fallback for those, or update the substitution prefix in build.sh to match upstream's current wording."
fi

if [ "$MODE" = "check" ]; then
  log "check complete -- no container built, no network touched beyond what's already cached"
  exit 0
fi

log "=== starting local mirror-cache HTTP server on 0.0.0.0:${CACHE_PORT} ==="
# Bound to all interfaces (not just loopback) because the build container
# reaches it via --add-host=mirror-cache:host-gateway, which resolves to the
# host's bridge/gateway IP, not 127.0.0.1. Only runs for the duration of this
# build (killed by the trap below) -- isolate the host if it's shared/exposed.
mkdir -p "$CACHE_DIR"
( cd "$CACHE_DIR" && exec python3 -m http.server "$CACHE_PORT" --bind 0.0.0.0 >/dev/null 2>&1 ) &
CACHE_PID=$!
trap 'kill "$CACHE_PID" 2>/dev/null || true' EXIT
sleep 1
kill -0 "$CACHE_PID" 2>/dev/null || die "local mirror-cache server failed to start on port ${CACHE_PORT}"

log "=== building the vyos-mirror-aware Docker container image ==="
docker build -t vyos/vyos-build:mirror "${WORKSPACE}/vyos-build/docker"

for arch in "${ARCHES[@]}"; do
  log "=== building flavor '${FLAVOR}' for ${arch} (mirror-only) ==="
  # mirrors/ and the generated gitconfig are bind-mounted at the SAME
  # absolute path inside the container as on the host, on purpose: the
  # insteadOf config's file:// URLs are host-absolute paths, and rewriting
  # them to a container-relative mount point would break the rewrite.
  docker run --rm --privileged \
    --add-host=mirror-cache:host-gateway \
    -e GOSU_UID="$(id -u)" \
    -e GOSU_GID="$(id -g)" \
    -e GIT_CONFIG_GLOBAL="${GITCONFIG}" \
    -v "${GITCONFIG}:${GITCONFIG}:ro" \
    -v "${MIRRORS_DIR}:${MIRRORS_DIR}:ro" \
    -v "${WORKSPACE}/vyos-build:/vyos-build" \
    -w /vyos-build \
    vyos/vyos-build:mirror \
    ./build-vyos-image "$FLAVOR" --architecture "$arch"
done

log "=== build complete -- ISO(s) under ${WORKSPACE}/vyos-build/build/ ==="
