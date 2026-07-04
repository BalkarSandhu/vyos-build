#!/usr/bin/env bash
# sync.sh -- pull latest upstream state for every dependency in manifest/repos.json,
# reapply local patches on top, and update the manifest + bundles. Never pushes
# anywhere by default -- review the diff, then re-run with --push when satisfied.
#
# Usage:
#   ./sync.sh --check            report drift only, write nothing
#   ./sync.sh                    apply: fetch, reapply patches, update manifest/bundles locally
#   ./sync.sh --push             apply, then git-push this repo to $MIRROR_REMOTE (default: origin)
#   ./sync.sh --repo <name>      limit to a single dependency (retry after fixing a conflict)
#
# Conflict handling: if local patches (patches/<name>/*.patch) fail to apply
# on top of new upstream content, that repo's pin is LEFT UNCHANGED, the
# conflict is logged, and sync.sh continues to the next repo. Exit code is
# non-zero if any repo needs manual attention -- check the summary at the end.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${HERE}/lib/common.sh"

MODE="apply"
DO_PUSH=0
ONLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --check|--dry-run) MODE="check"; shift ;;
    --push) DO_PUSH=1; shift ;;
    --repo) ONLY="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: $0 [--check] [--push] [--repo <name>]"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
done

check_prereqs
mkdir -p "$MIRRORS_DIR" "$BUNDLES_DIR" "$CACHE_DIR"

conflicts=()
advanced=()
unchanged=0

sync_one_git_entry() {
  local entry="$1"
  local name url ref_type pin moving frozen dest
  name="$(jq -r '.name' <<<"$entry")"
  url="$(jq -r '.scm_url' <<<"$entry")"
  ref_type="$(jq -r '.ref_type' <<<"$entry")"
  pin="$(jq -r '.pin' <<<"$entry")"
  moving="$(jq -r '.moving' <<<"$entry")"
  frozen="$(jq -r '.frozen_commit // empty' <<<"$entry")"
  dest="${MIRRORS_DIR}/${name}"

  if [ ! -d "$dest/.git" ]; then
    log "${name}: not present locally yet -- run setup.sh first, skipping"
    return
  fi

  if [ "$moving" != "true" ]; then
    # Non-moving entry: only action needed is if the manifest's own pin was
    # hand-edited to a new tag/commit since the last sync.
    local current
    current="$(resolved_commit "$dest")"
    local target_commit=""
    if git -C "$dest" rev-parse -q --verify "${pin}^{commit}" >/dev/null 2>&1; then
      target_commit="$(git -C "$dest" rev-parse "${pin}^{commit}")"
    fi
    if [ -n "$target_commit" ] && [ "$target_commit" = "$current" ]; then
      unchanged=$((unchanged + 1))
      return
    fi
    log "${name}: pin '${pin}' not resolvable from current shallow clone -- re-cloning to check"
    if [ "$MODE" = "check" ]; then
      log "${name}: [check] would re-clone at ${ref_type}=${pin}"
      return
    fi
    if clone_pinned "$name" "$url" "$ref_type" "$pin" "$dest.new"; then
      rm -rf "$dest"
      mv "$dest.new" "$dest"
      if apply_local_patches "$name" "$dest"; then
        regenerate_bundle "$name" "$dest"
        set_frozen_commit "$name" "$(resolved_commit "$dest")"
        advanced+=("$name (re-pinned to ${pin})")
      else
        conflicts+=("$name: local patches do not apply on re-pinned ${pin}")
      fi
    else
      conflicts+=("$name: failed to clone new pin ${pin}")
    fi
    return
  fi

  # Moving-branch entry: fetch current tip, compare to frozen_commit.
  if ! git -C "$dest" fetch --quiet origin "$pin" 2>/dev/null; then
    conflicts+=("$name: fetch of branch '${pin}' failed")
    return
  fi
  local new_tip
  new_tip="$(git -C "$dest" rev-parse FETCH_HEAD)"

  if [ -n "$frozen" ] && [ "$frozen" = "$new_tip" ]; then
    unchanged=$((unchanged + 1))
    return
  fi

  log "${name}: upstream ${pin} moved $( [ -n "$frozen" ] && echo "${frozen:0:12} -> " )${new_tip:0:12}"
  if [ "$MODE" = "check" ]; then
    log "${name}: [check] would advance to ${new_tip:0:12} and reapply local patches"
    return
  fi

  local prior_head
  prior_head="$(resolved_commit "$dest")"
  git -C "$dest" checkout --quiet --detach FETCH_HEAD

  if apply_local_patches "$name" "$dest"; then
    regenerate_bundle "$name" "$dest"
    set_frozen_commit "$name" "$new_tip"
    advanced+=("$name (${frozen:-none} -> ${new_tip:0:12})")
  else
    log "${name}: reverting working tree to last known-good commit ${prior_head:0:12} -- pin NOT advanced"
    git -C "$dest" checkout --quiet --detach "$prior_head"
    conflicts+=("$name: local patches conflict against new upstream ${new_tip:0:12} -- resolve patches/${name}/ manually, then re-run: ./sync.sh --repo ${name}")
  fi
}

sync_one_artifact() {
  local entry="$1"
  local name url version sha256 moving dest_dir dest_file
  name="$(jq -r '.name' <<<"$entry")"
  url="$(jq -r '.url' <<<"$entry")"
  version="$(jq -r '.version' <<<"$entry")"
  sha256="$(jq -r '.checksum_sha256 // empty' <<<"$entry")"
  moving="$(jq -r '.moving' <<<"$entry")"
  dest_dir="${CACHE_DIR}/${name}"
  dest_file="${dest_dir}/$(basename "$url")"

  if [ "$moving" != "true" ] && [ -f "$dest_file" ] && [ -n "$sha256" ]; then
    unchanged=$((unchanged + 1))
    return
  fi

  if [ "$MODE" = "check" ]; then
    log "${name}: [check] would (re)download ${version} from ${url}"
    return
  fi

  mkdir -p "$dest_dir"
  local tmp="${dest_file}.new"
  if ! curl -fsSL --retry 3 -o "$tmp" "$url"; then
    conflicts+=("${name}: download failed from ${url}")
    return
  fi
  local new_sha
  new_sha="$(sha256sum "$tmp" | awk '{print $1}')"

  if [ "$moving" = "true" ]; then
    mv "$tmp" "$dest_file"
    set_artifact_checksum "$name" "$new_sha"
    advanced+=("${name} (unpinned/moving artifact -- checksum recorded: ${new_sha:0:12})")
    return
  fi

  if [ -z "$sha256" ]; then
    mv "$tmp" "$dest_file"
    set_artifact_checksum "$name" "$new_sha"
    advanced+=("${name} (first sync -- checksum now pinned: ${new_sha:0:12})")
  elif [ "$sha256" = "$new_sha" ]; then
    mv "$tmp" "$dest_file"
    unchanged=$((unchanged + 1))
  else
    rm -f "$tmp"
    conflicts+=("${name}: TAMPER/DRIFT WARNING -- content at ${url} changed under version ${version} (expected sha256 ${sha256:0:12}, got ${new_sha:0:12}). Not overwriting cached artifact.")
  fi
}

log "=== syncing git-based dependencies (mode: ${MODE}) ==="
while IFS= read -r entry; do
  n="$(jq -r '.name' <<<"$entry")"
  [ -n "$ONLY" ] && [ "$ONLY" != "$n" ] && continue
  sync_one_git_entry "$entry"
done < <(all_git_entries)

log "=== syncing non-git artifacts ==="
while IFS= read -r entry; do
  n="$(jq -r '.name' <<<"$entry")"
  [ -n "$ONLY" ] && [ "$ONLY" != "$n" ] && continue
  sync_one_artifact "$entry"
done < <(all_artifact_entries)

if [ "$MODE" = "apply" ]; then
  touch_last_synced
fi

log "=== sync summary ==="
log "unchanged: ${unchanged}"
log "advanced:  ${#advanced[@]}"
for a in "${advanced[@]:-}"; do [ -n "$a" ] && log "  + $a"; done
log "conflicts: ${#conflicts[@]}"
for c in "${conflicts[@]:-}"; do [ -n "$c" ] && log "  ! $c"; done

if [ "$MODE" = "apply" ] && [ "${#advanced[@]}" -gt 0 -o -n "$(git -C "$MIRROR_ROOT" status --porcelain -- manifest bundles 2>/dev/null || true)" ]; then
  ( cd "$MIRROR_ROOT" && git add manifest bundles && \
    git commit --quiet -m "sync: refresh $((${#advanced[@]})) dependency pin(s), $(date -u +%Y-%m-%d)" ) \
    && log "committed manifest/bundle updates locally"
fi

if [ "$DO_PUSH" -eq 1 ]; then
  [ "$MODE" = "check" ] && die "--push cannot be combined with --check"
  remote="${MIRROR_REMOTE:-origin}"
  log "pushing to remote '${remote}' (auth: whatever SSH deploy key / credential helper is configured for it)"
  ( cd "$MIRROR_ROOT" && git push "$remote" HEAD )
fi

if [ "${#conflicts[@]}" -gt 0 ]; then
  die "${#conflicts[@]} dependency/dependencies need manual attention (see '!' lines above)"
fi

log "sync complete"
