#!/usr/bin/env bash
# setup.sh -- clone every repository vyos-build needs (per manifest/repos.json)
# into a local working directory, pinned to the exact ref recorded there.
#
# Usage: ./setup.sh [--skip-artifacts] [--only <name>]
#
# Idempotent: re-running skips anything already cloned. NOTE this only checks
# "is something here", not "is it at today's manifest pin" -- if you hand-edit
# a pin in manifest/repos.json after the initial clone, use sync.sh (which
# does check and reconcile pins), not another run of setup.sh.
#
# Shallow clones (--depth 1) by default; falls back to a full clone only when
# the remote won't serve a shallow fetch for the requested ref (see
# lib/common.sh:clone_pinned).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${HERE}/lib/common.sh"

SKIP_ARTIFACTS=0
ONLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --skip-artifacts) SKIP_ARTIFACTS=1; shift ;;
    --only) ONLY="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--skip-artifacts] [--only <repo-name>]"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
done

check_prereqs
mkdir -p "$MIRRORS_DIR" "$CACHE_DIR"

log "=== Stage 1/2: cloning pinned git repositories into ${MIRRORS_DIR} ==="

fail_count=0
total=0

while IFS= read -r entry; do
  name="$(jq -r '.name' <<<"$entry")"
  [ -n "$ONLY" ] && [ "$ONLY" != "$name" ] && continue
  url="$(jq -r '.scm_url' <<<"$entry")"
  ref_type="$(jq -r '.ref_type' <<<"$entry")"
  pin="$(jq -r '.pin' <<<"$entry")"
  moving="$(jq -r '.moving' <<<"$entry")"
  dest="${MIRRORS_DIR}/${name}"

  total=$((total + 1))
  if [ "$moving" = "true" ]; then
    log "-- ${name}: pinned to moving branch '${pin}' -- cloning current tip (sync.sh will freeze this on first sync)"
  fi

  if ! clone_pinned "$name" "$url" "$ref_type" "$pin" "$dest"; then
    log "FAILED to clone ${name} from ${url}"
    fail_count=$((fail_count + 1))
    continue
  fi

  if ! apply_local_patches "$name" "$dest"; then
    log "FAILED to apply local patches for ${name} -- repo left at upstream pin, unpatched"
    fail_count=$((fail_count + 1))
  fi
done < <(all_git_entries)

log "git stage complete: $((total - fail_count))/${total} repositories ready"

if [ "$SKIP_ARTIFACTS" -eq 1 ]; then
  log "skipping non-git artifact downloads (--skip-artifacts)"
else
  log "=== Stage 2/2: caching non-git artifacts into ${CACHE_DIR} ==="
  while IFS= read -r entry; do
    aname="$(jq -r '.name' <<<"$entry")"
    [ -n "$ONLY" ] && [ "$ONLY" != "$aname" ] && continue
    url="$(jq -r '.url' <<<"$entry")"
    version="$(jq -r '.version' <<<"$entry")"
    sha256="$(jq -r '.checksum_sha256 // empty' <<<"$entry")"
    dest_dir="${CACHE_DIR}/${aname}"
    dest_file="${dest_dir}/$(basename "$url")"

    mkdir -p "$dest_dir"
    if [ -f "$dest_file" ]; then
      log "skip ${aname}: already cached ($(basename "$dest_file"))"
      continue
    fi

    log "downloading ${aname} ${version} <- ${url}"
    if ! curl -fsSL --retry 3 -o "$dest_file" "$url"; then
      log "FAILED to download ${aname} from ${url}"
      fail_count=$((fail_count + 1))
      continue
    fi

    if [ -n "$sha256" ]; then
      echo "${sha256}  ${dest_file}" | sha256sum -c - >/dev/null \
        || { log "CHECKSUM MISMATCH for ${aname} -- removing"; rm -f "$dest_file"; fail_count=$((fail_count + 1)); continue; }
      log "verified ${aname} sha256"
    else
      log "NOTE: ${aname} has no pinned checksum in the manifest yet (unpinned/vendor-only source) -- caching as-is"
    fi

    sig_url="$(jq -r '.sig_url // empty' <<<"$entry")"
    if [ -n "$sig_url" ]; then
      curl -fsSL --retry 3 -o "${dest_file}.sig" "$sig_url" \
        && log "fetched detached signature for ${aname} (verify with gpg before trusting)" \
        || log "WARNING: could not fetch signature for ${aname}"
    fi
  done < <(all_artifact_entries)
fi

if [ "$fail_count" -gt 0 ]; then
  die "${fail_count} item(s) failed -- see log above. Re-run setup.sh to retry (safe, idempotent)."
fi

log "setup complete: all pinned sources are present under ${MIRRORS_DIR} and ${CACHE_DIR}"
