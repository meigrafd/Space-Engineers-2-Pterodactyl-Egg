# Local LinuxCompat fixes

`tools/update-linux-compat.sh` applies every `*.patch` in this folder (in name
order, `patch -p1`, paths `a/ClientPlugin/...`) to
[CometWorks/linux-compat2](https://github.com/CometWorks/linux-compat2) before
the result goes into `linux-compat2/` and the image.

Use it when a game update breaks LinuxCompat and upstream has no release yet,
e.g. with the diff of an open upstream pull request:

```bash
{ echo "Upstream-PR: CometWorks/linux-compat2#123"; echo; gh pr diff 123 -R CometWorks/linux-compat2; } \
  > patches/linux-compat/0001-short-description.patch
```

A patch is skipped (and can be deleted) when its `Upstream-PR` is merged or
when upstream already contains it unchanged. A patch that fits neither way
makes the update workflow fail; nothing is changed then.
