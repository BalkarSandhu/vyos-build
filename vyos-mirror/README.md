# vyos-mirror

A resilience layer around [`vyos-build`](https://github.com/vyos/vyos-build):
a pinned manifest of every upstream repository/tarball the `rolling` build
touches, scripts to mirror them, and a build path that never needs those
upstreams to be reachable.

**Where this currently lives:** for this delivery, `vyos-mirror/` is a
subdirectory inside a `vyos-build` checkout (so it could be reviewed and
pushed within that repo's branch). It's fully self-contained -- to run it
for real, extract this directory to its own git repository (e.g. named
`vyos-mirror`) and push it there:

```
cp -a vyos-mirror /path/to/new/vyos-mirror
cd /path/to/new/vyos-mirror
git init
git add -A && git commit -m "Initial vyos-mirror scaffold"
git remote add origin git@github.com:<you>/vyos-mirror.git
git push -u origin main
```

Everything below assumes you're operating from that extracted, standalone
repo. `setup.sh` / `sync.sh` / `build.sh` work identically either way --
`MIRROR_ROOT` is always derived from the scripts' own location.

## What this does and does not cover

Confirmed scope for this build-out:

| | |
|---|---|
| Tracking | `rolling` (VyOS 1.5) |
| Architectures | amd64 + arm64 |
| Mirror storage | pinned manifest (`manifest/repos.json`) + one git bundle per repo, via Git LFS |
| Push auth | SSH deploy key on the mirror remote |

Three tiers of dependency, mirrored to different degrees (see
`manifest/repos.json` for the full, exact list of ~80 entries):

1. **~68 git repositories** (package sources, plus a handful cloned at
   Docker-image-build time) -- fully mirrored, and `build.sh` makes the ISO
   build use **only** these via a `git config url.insteadOf` rewrite. No
   `vyos-build` source is patched for this; it works on an unmodified
   checkout.
2. **9 "core OS" repositories** (`vyos-1x`, `vyos-cloud-init`,
   `vyos-http-api-tools`, `live-boot`, `hvinfo`, `vyatta-bash`,
   `vyatta-biosdevname`, `vyatta-cfg`, `vyos-live-build`) -- **mirrored as
   source backup only**, per your explicit scope choice. `vyos-build` itself
   never compiles these; the ISO installs their prebuilt `.deb`s from
   `packages.vyos.net/repositories/rolling` today, and still will after this
   project. If `packages.vyos.net` is down, you have the source safe, but
   `build.sh` cannot complete an ISO build until it's back up. Going further
   (building these from source and serving them from a local APT repo) was
   explicitly descoped -- see the note in `manifest/repos.json`'s
   `core_os_sources` if you want to revisit that later.
3. **12 non-git artifacts** (Linux kernel tarball, a handful of out-of-tree
   driver sources, a few Docker-build-time downloads) -- cached and
   checksummed by `setup.sh`/`sync.sh`. `build.sh` redirects these to the
   local cache on a **best-effort** basis (see "How build.sh enforces
   mirror-only" below) -- verify with `build.sh --check` before relying on
   it for a genuinely air-gapped build.

Debian's own package mirrors (`deb.debian.org`) are treated as out of scope
-- that network is already globally redundant, unlike VyOS's single
`packages.vyos.net` endpoint.

## Prerequisites

- **OS**: developed against Ubuntu 24.04. The scripts are otherwise
  distro-agnostic bash (`bash`, `git`, `jq`, `curl`, `python3`) -- the actual
  VyOS build always happens inside the Docker container regardless of host
  distro.
- **Docker**: a working `docker` install, and your user in the `docker`
  group (`sudo usermod -aG docker $USER`, then re-login) so you don't need
  `sudo docker` everywhere.
- **Packages**: `git`, `jq`, `curl`, `python3` on the host. Install on
  Ubuntu/Debian with:
  ```
  sudo apt-get update && sudo apt-get install -y git jq curl python3 docker.io
  ```
- **Disk space**: budget generously. This mirrors ~69 upstream git
  histories (`linux-firmware`, `vpp`, `podman`, and `frr` are the largest),
  the Linux kernel + firmware tarballs, and then the actual ISO build on top
  (VyOS's own build process needs tens of GB for the container, package
  builds, and output images, per architecture). **200 GB free is a
  reasonable starting budget** for a full mirror plus amd64+arm64 builds;
  trim by mirroring a subset (`--only <name>` on `setup.sh`) if you don't
  need everything.
- **RAM**: 8 GB minimum, more is better -- the kernel and FRR builds are the
  heaviest.
- **Network**: outbound HTTPS to GitHub, GitLab (salsa.debian.org,
  gitlab.isc.org, gitlab.com), git.kernel.org, git.w1.fi, and
  packages.vyos.net for the initial `setup.sh`/`sync.sh` run. `build.sh`
  itself needs none of that once the mirror is populated (mod the residual
  Group 2/3 dependencies noted above).
- **GitHub access**: an SSH deploy key for your `vyos-mirror` repo, added as
  a deploy key with write access (Settings -> Deploy keys), and loaded in
  your agent (`ssh-add ~/.ssh/vyos-mirror-deploy-key`) before running
  `sync.sh --push`.

## Quick start

```
git clone git@github.com:<you>/vyos-mirror.git
cd vyos-mirror

./setup.sh                 # clone everything, pinned, shallow-first
./build.sh                 # build the ISO(s) from the mirror only
```

ISOs land under `workspace/vyos-build/build/` after `build.sh` finishes
(one per architecture requested).

Common variations:

```
./setup.sh --only frr             # (re)populate a single dependency
./build.sh --check                # preview the artifact-URL rewrite plan, build nothing
./build.sh --arch amd64           # single architecture instead of both
./build.sh --strict               # fail instead of warn if a rewrite can't be matched
```

## Keeping the mirror current: sync.sh

```
./sync.sh --check          # report what upstream has changed, write nothing
./sync.sh                  # fetch, reapply any local patches, update manifest + bundles locally
./sync.sh --push           # same, then git push this repo (uses your SSH deploy key)
```

What it does per dependency:

- **Tag/commit-pinned repos** (the majority): left alone unless you've
  hand-edited that entry's `pin` in `manifest/repos.json` -- in which case
  `sync.sh` re-clones at the new pin, reapplies patches, and updates the
  bundle.
- **Moving-branch repos** (`vyos-1x` and 8 others still on `rolling`, plus
  `FDio/vpp` on `stable/2510`): fetches the branch tip, and if it's moved
  past the recorded `frozen_commit`, reapplies any `patches/<name>/` on top.
  If the patches still apply, the pin advances and the bundle is refreshed.
  **If they don't, the pin is left exactly where it was, the working tree is
  reverted, and the conflict is printed** -- see `patches/README.md` for how
  to rebase it by hand, then re-run `./sync.sh --repo <name>`.
- **Artifacts**: re-downloaded and checksum-compared. First sync of an
  artifact with no known checksum pins one going forward; a checksum
  mismatch against a previously-pinned, non-moving artifact is treated as a
  tamper/drift warning and the cached copy is **not** overwritten.

`sync.sh` never pushes unless you pass `--push`, and never force-pushes or
discards a patch it can't reapply -- conflicts always stop that one
dependency and get logged, while the rest of the sync continues.

### Manual vs. scheduled

Run `sync.sh` (the real, writing kind) **manually**. Patch-reapply conflicts
need a human to actually look at the diff; nothing in this design should
auto-resolve one.

`./.github/workflows/sync-mirror.yml` is included and recommended, but only
in **report-only** mode: it runs `sync.sh --check` weekly and files/updates
a `mirror-drift` issue when upstream has moved. It intentionally does not
run a real `sync.sh` or push -- that stays a manual decision once you've
read what changed.

## How build.sh enforces "mirror-only"

Two different strengths of guarantee, and it's worth knowing which is which:

- **Git dependencies -- hard guarantee.** `build.sh` generates a `git config
  url.<local-path>.insteadOf <upstream-url>` mapping for every entry in the
  manifest and points `GIT_CONFIG_GLOBAL` at it for the build container. Any
  `git clone <upstream-url>` `vyos-build`'s own (unmodified)
  `scripts/package-build/*/build.py` issues transparently resolves to the
  local mirror. This was verified end-to-end against a throwaway repo while
  building this project -- it's a standard, well-defined git feature, not a
  guess.
- **Non-git artifacts -- best-effort guarantee.** These are plain
  file/tarball downloads (Linux kernel, a few out-of-tree drivers, some
  Docker-build-time tools), several of which get their final URL built from
  an f-string or shell interpolation upstream (version, architecture).
  `build.sh` rewrites the **stable prefix** of each known URL (everything up
  to the final path segment) to point at a short-lived local HTTP server
  backed by `cache/`, inside a disposable copy of the mirrored `vyos-build`
  tree -- it does not touch the canonical mirror. This is text substitution
  against whatever `vyos-build`'s scripts currently say, so it can silently
  match zero files if upstream rewords something. `build.sh` reports a match
  count per artifact; run `build.sh --check` first, and pass `--strict` if
  you want a zero-match to hard-fail the build rather than fall back to a
  live download for that one artifact.
- **Group 2 (`vyos-1x` and friends) and Debian's own mirrors** are not
  intercepted at all -- see "What this does and does not cover" above.

## Repository layout

```
vyos-mirror/
├── README.md
├── setup.sh              # first clone / cache population (idempotent)
├── sync.sh               # pull upstream, reapply patches, update pins (never force-pushes)
├── build.sh              # build the ISO from the mirror only
├── lib/common.sh         # shared bash helpers sourced by all three scripts above
├── manifest/
│   └── repos.json        # the pinned dependency list -- config/source of truth
├── bundles/              # git bundles, one per repo -- the mirrored source (Git LFS)
├── patches/
│   ├── README.md         # patch convention
│   └── <name>/*.patch    # your local patches, if any (rare -- empty by default)
├── mirrors/              # gitignored: working-tree clones setup.sh/sync.sh maintain
├── cache/                # gitignored: downloaded tarballs/vendor artifacts
├── workspace/            # gitignored: disposable copy build.sh builds from
└── .github/workflows/
    └── sync-mirror.yml   # weekly drift *report*, no writes/pushes
```

## Which version this tracks, and how to retarget it

`manifest/repos.json`'s `vyos_train` (`"rolling"`) and each entry's `pin`
describe what's currently mirrored. To track a different VyOS release
branch (e.g. `sagitta` for 1.4 LTS) instead:

1. In a real `vyos-build` checkout on the branch you want, regenerate this
   manifest's `package_sources`/`core_os_sources`/`artifact_sources` from
   that branch's `scripts/package-build/*/package.toml`,
   `docker/Dockerfile`, and `data/defaults.toml` (pins differ per branch --
   `sagitta` will have older FRR/kernel/etc. versions than `rolling`).
2. Update `vyos_train`, `vyos_version`, and `vyos_build.pin` at the top of
   `manifest/repos.json` to match.
3. Run `./setup.sh` fresh (or `--only` the entries that actually changed).

There's no automation for this regeneration step yet -- it's a manual,
occasional operation, not something `sync.sh` does implicitly (switching
branches mid-mirror is a bigger decision than a routine sync).

## Troubleshooting

- **`required command 'jq' not found`** -- install it (`apt-get install
  jq`); every script depends on it for manifest parsing.
- **`setup.sh` reports "skip <name>: already present" but you changed its
  pin** -- expected; `setup.sh`'s idempotency check only asks "is something
  here", not "is it at today's pin". Use `./sync.sh --repo <name>` to
  reconcile a hand-edited pin, not another `setup.sh` run.
- **`sync.sh` reports a CONFLICT for a moving-branch repo** -- your local
  patch in `patches/<name>/` no longer applies on top of the new upstream
  commit. The repo's pin was left unchanged and its working tree reverted --
  nothing is broken, but that repo won't advance until you rebase the patch
  (see `patches/README.md`) and re-run `./sync.sh --repo <name>`.
- **`sync.sh` reports a TAMPER/DRIFT WARNING for an artifact** -- content at
  a supposedly-fixed version/URL changed checksum. Could be legitimate
  (upstream silently re-cut a release) or could be worth double-checking
  before trusting it; the cached copy is left as-is either way until you
  investigate.
- **`build.sh` fails with "mirrors/vyos-build not present"** -- run
  `./setup.sh` first; `build.sh` refuses to guess at a mirror state.
- **`build.sh --strict` fails with "artifact URL(s) had no match"** -- an
  upstream script changed its download URL wording since this manifest was
  written. Drop `--strict` to let that one artifact fall back to a live
  download, or update the corresponding `url` prefix logic if you want the
  hard guarantee restored.
- **Docker build/run fails on permissions inside the container** -- the
  container's `entrypoint.sh` maps to your host UID/GID via `GOSU_UID` /
  `GOSU_GID`, which `build.sh` already sets from `id -u`/`id -g`. If you
  still see permission errors, check that the `workspace/` tree itself is
  owned by that same user on the host.
- **`docker run --add-host=...:host-gateway` is rejected** -- needs Docker
  20.10+; upgrade if you're on an older Engine.
- **Fresh clone of a Salsa (`salsa.debian.org`) or `gitlab.isc.org` package
  fails to shallow-fetch a pinned commit** -- expected for some GitLab
  instances; `clone_pinned` in `lib/common.sh` automatically falls back to a
  full clone in that case and logs it, it's not an error.
