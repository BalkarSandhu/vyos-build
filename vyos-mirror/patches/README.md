# Local patches

If you carry a custom patch against one of the mirrored sources, drop it here as:

```
patches/<name>/0001-short-description.patch
```

`<name>` must match a `name` field in `manifest/repos.json`. Patches must be
in `git format-patch` (mbox) form -- generate them with:

```
git -C mirrors/<name> format-patch -1 <commit> --stdout > patches/<name>/0001-my-change.patch
```

`setup.sh` and `sync.sh` apply every `*.patch` file in a repo's directory, in
filename order, via `git am` on top of the pinned commit. If a patch stops
applying after an upstream sync, the affected repo's pin is left unchanged,
the conflict is logged, and you'll need to rebase the patch by hand:

```
git -C mirrors/<name> am --abort        # if a failed attempt left it dangling
git -C mirrors/<name> checkout <new-pinned-commit>
git -C mirrors/<name> am patches/<name>/*.patch   # fix conflicts as usual
git -C mirrors/<name> format-patch <new-pinned-commit> --stdout > patches/<name>/0001-my-change.patch
./sync.sh --repo <name>
```

No directory here means no patches -- that's the common case.
