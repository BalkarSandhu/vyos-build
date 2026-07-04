#!/usr/bin/env bash
# Shared helpers for setup.sh / sync.sh / build.sh. Not meant to be run directly.

MIRROR_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MANIFEST="${MIRROR_ROOT}/manifest/repos.json"
MIRRORS_DIR="${MIRROR_ROOT}/mirrors"
BUNDLES_DIR="${MIRROR_ROOT}/bundles"
CACHE_DIR="${MIRROR_ROOT}/cache"
PATCHES_DIR="${MIRROR_ROOT}/patches"

log()  { printf '[%s] %s\n' "$(date -u +'%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo '----')" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command '$1' not found in PATH"
}

check_prereqs() {
  require_cmd git
  require_cmd jq
  require_cmd curl
}

# jq_manifest <jq-filter> -- run a jq filter against the manifest, compact output
jq_manifest() {
  jq -c "$1" "$MANIFEST"
}

# all_git_entries -- emit one compact JSON object per git-based dependency
# (vyos_build root + package_sources + core_os_sources), tagging its source array.
all_git_entries() {
  jq -c '
    [ (.vyos_build + {category: (.vyos_build.category // "root")}) ]
    + .package_sources
    + .core_os_sources
    | .[]
  ' "$MANIFEST"
}

all_artifact_entries() {
  jq -c '.artifact_sources[]' "$MANIFEST"
}

# clone_pinned <name> <scm_url> <ref_type> <ref> <dest_dir>
# Idempotent: does nothing if dest_dir already exists and HEAD matches the
# resolved pin. Shallow by default (--depth 1); falls back to a full clone
# when the remote won't serve a shallow fetch for the given ref (some
# non-GitHub hosts, notably older Salsa/GitLab and gitlab.isc.org setups,
# reject `git fetch --depth 1 origin <sha>` for arbitrary commits).
clone_pinned() {
  local name="$1" url="$2" ref_type="$3" ref="$4" dest="$5"

  if [ -d "$dest/.git" ]; then
    local current
    current="$(git -C "$dest" rev-parse HEAD 2>/dev/null || echo "")"
    if [ -n "$current" ]; then
      log "skip ${name}: already present at ${current:0:12}"
      return 0
    fi
  fi

  rm -rf "$dest"
  mkdir -p "$(dirname "$dest")"

  case "$ref_type" in
    tag|branch)
      if git clone --quiet --depth 1 --branch "$ref" "$url" "$dest" 2>/dev/null; then
        log "cloned ${name} (shallow, ${ref_type}=${ref})"
        return 0
      fi
      log "shallow clone by ${ref_type} failed for ${name}, falling back to full clone"
      git clone --quiet "$url" "$dest"
      git -C "$dest" checkout --quiet "$ref"
      ;;
    commit)
      mkdir -p "$dest"
      git -C "$dest" init --quiet
      git -C "$dest" remote add origin "$url"
      if git -C "$dest" fetch --quiet --depth 1 origin "$ref" 2>/dev/null; then
        git -C "$dest" checkout --quiet FETCH_HEAD
        log "cloned ${name} (shallow fetch-by-commit, ${ref})"
        return 0
      fi
      log "shallow fetch-by-commit failed for ${name}, falling back to full clone"
      rm -rf "$dest"
      git clone --quiet "$url" "$dest"
      git -C "$dest" checkout --quiet "$ref"
      ;;
    *)
      die "unknown ref_type '${ref_type}' for ${name}"
      ;;
  esac
  log "cloned ${name} (full history, ${ref_type}=${ref})"
}

# resolved_commit <dest_dir>
resolved_commit() {
  git -C "$1" rev-parse HEAD
}

# apply_local_patches <name> <dest_dir>
# Applies patches/<name>/*.patch (in filename order) on top of whatever is
# currently checked out. Returns non-zero and leaves an aborted `git am` on
# conflict -- callers must treat that as a stop-and-flag condition, never
# force through it.
apply_local_patches() {
  local name="$1" dest="$2"
  local pdir="${PATCHES_DIR}/${name}"
  [ -d "$pdir" ] || return 0
  shopt -s nullglob
  local patches=("$pdir"/*.patch)
  shopt -u nullglob
  [ "${#patches[@]}" -eq 0 ] && return 0

  log "applying ${#patches[@]} local patch(es) to ${name}"
  if ! git -C "$dest" am --quiet "${patches[@]}" 2>"${dest}.am.log"; then
    git -C "$dest" am --abort >/dev/null 2>&1 || true
    log "CONFLICT: local patches for ${name} do not apply on the new pin -- see ${dest}.am.log"
    return 1
  fi
  rm -f "${dest}.am.log"
  return 0
}

# set_frozen_commit <name> <commit> -- record the commit a moving branch (or
# a manually re-pinned tag/commit entry) resolved to, atomically.
set_frozen_commit() {
  local name="$1" commit="$2"
  jq --arg n "$name" --arg c "$commit" '
    (if .vyos_build.name == $n then .vyos_build.frozen_commit = $c else . end) as $r
    | $r
    | (.package_sources[] |= (if .name == $n then .frozen_commit = $c else . end))
    | (.core_os_sources[] |= (if .name == $n then .frozen_commit = $c else . end))
  ' "$MANIFEST" > "${MANIFEST}.tmp" && mv "${MANIFEST}.tmp" "$MANIFEST"
}

# set_artifact_checksum <name> <sha256>
set_artifact_checksum() {
  local name="$1" sha="$2"
  jq --arg n "$name" --arg s "$sha" '
    (.artifact_sources[] |= (if .name == $n then .checksum_sha256 = $s else . end))
  ' "$MANIFEST" > "${MANIFEST}.tmp" && mv "${MANIFEST}.tmp" "$MANIFEST"
}

touch_last_synced() {
  jq --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo unknown)" '.last_synced = $t' \
    "$MANIFEST" > "${MANIFEST}.tmp" && mv "${MANIFEST}.tmp" "$MANIFEST"
}

# regenerate_bundle <name> <dest_dir>
regenerate_bundle() {
  local name="$1" dest="$2"
  mkdir -p "$BUNDLES_DIR"
  git -C "$dest" bundle create "${BUNDLES_DIR}/${name}.bundle" --all --quiet \
    && log "bundle refreshed: ${name}.bundle"
}

# generate_insteadof_config <output_gitconfig_path>
# Writes a gitconfig that transparently rewrites every manifest scm_url to
# the local mirror working tree via `url.<local>.insteadOf`. Point GIT_CONFIG_GLOBAL
# (or --config-env) at this file so vyos-build's own, unmodified package-build
# scripts resolve their git clones locally with zero code changes upstream.
generate_insteadof_config() {
  local out="$1"
  : > "$out"
  all_git_entries | while IFS= read -r entry; do
    local name url dest
    name="$(jq -r '.name' <<<"$entry")"
    url="$(jq -r '.scm_url' <<<"$entry")"
    dest="${MIRRORS_DIR}/${name}"
    [ -d "$dest/.git" ] || continue
    {
      echo "[url \"file://${dest}\"]"
      echo "    insteadOf = ${url}"
      # also cover the common .git-suffix / no-suffix variants of the same URL
      echo "[url \"file://${dest}\"]"
      if [[ "$url" == *.git ]]; then
        echo "    insteadOf = ${url%.git}"
      else
        echo "    insteadOf = ${url}.git"
      fi
    } >> "$out"
  done
  log "wrote git insteadOf mirror config: $out"
}
