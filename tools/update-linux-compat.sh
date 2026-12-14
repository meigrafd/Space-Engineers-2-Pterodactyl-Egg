#!/usr/bin/env bash
{
set -Eeuo pipefail

# Download LinuxCompat (CometWorks/linux-compat2), apply the local patches from
# patches/linux-compat/*.patch and replace <dir>/linux-compat2 with the result.
#
# A local patch carries a fix that upstream has not released yet (for example
# after a game update changed an interface). Once upstream contains the same
# change, the patch no longer applies forward but applies in reverse: it is
# then skipped and can be deleted. A patch whose header names an upstream pull
# request (a line "Upstream-PR: owner/repo#123" before the first "diff") is
# also skipped once that pull request is merged, even if upstream merged a
# changed version of it. A patch that fits none of this stops the update and
# leaves <dir>/linux-compat2 untouched. GITHUB_TOKEN is used for the pull
# request lookup if set.
#
# Usage: update-linux-compat.sh [-k] <dir> [ref]
#   <dir>  folder that contains (or will contain) linux-compat2, e.g. the repo
#          root or <server volume>/CometWorks
#   ref    branch, tag or full commit id of CometWorks/linux-compat2 (default: main)
#   -k     keep the previous folder as linux-compat2.bak-<date>

REPO_URL="https://github.com/CometWorks/linux-compat2"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH_DIR="${LINUX_COMPAT_PATCH_DIR:-$SCRIPT_DIR/../patches/linux-compat}"
KEEP_BACKUP=0
if [[ "${1:-}" == "-k" ]]; then KEEP_BACKUP=1; shift; fi
DEST_PARENT="${1:?usage: update-linux-compat.sh [-k] <dir> [ref]}"
REF="${2:-main}"
DEST="$DEST_PARENT/linux-compat2"

fail() { echo "ERROR: $*" >&2; exit 1; }
# pr_merged <owner/repo#number>: true if GitHub reports the pull request as merged.
pr_merged() {
  local repo="${1%#*}" number="${1##*#}" body
  local -a auth=()
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then auth=(-H "Authorization: Bearer $GITHUB_TOKEN"); fi
  body="$(curl -fsSL --retry 3 "${auth[@]}" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$repo/pulls/$number")" || return 1
  grep -q '"merged": *true' <<<"$body"
}

for c in curl tar patch git sed; do command -v "$c" >/dev/null || fail "$c is required"; done
[[ -d "$DEST_PARENT" ]] || fail "$DEST_PARENT does not exist"

if [[ "$REF" =~ ^[0-9a-f]{40}$ ]]; then
  COMMIT="$REF"
else
  COMMIT="$(git ls-remote "$REPO_URL" "refs/heads/$REF" "refs/tags/$REF" | head -1 | cut -f1)"
  [[ -n "$COMMIT" ]] || fail "ref '$REF' not found in $REPO_URL"
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
curl -fsSL --retry 3 "https://codeload.github.com/CometWorks/linux-compat2/tar.gz/$COMMIT" | tar -xz -C "$TMP"
SRC="$(find "$TMP" -mindepth 1 -maxdepth 1 -type d -name 'linux-compat2-*' -print -quit)"
[[ -n "$SRC" && -f "$SRC/ClientPlugin/ClientPlugin.xml" ]] || fail "unexpected archive layout"

# Only what Pulsar needs to compile the plugin, plus licence and readme.
STAGE="$TMP/stage"
mkdir -p "$STAGE"
for item in ClientPlugin Directory.Build.props LICENSE README.md; do
  [[ -e "$SRC/$item" ]] || fail "$item missing in upstream archive"
  cp -R "$SRC/$item" "$STAGE/"
done

APPLIED=() SKIPPED=()
shopt -s nullglob
for p in "$PATCH_DIR"/*.patch; do
  name="$(basename "$p")"
  upstream_pr="$(sed -n '/^diff /q; s/^Upstream-PR: *\([^ ]*\).*/\1/p' "$p" | head -1)"
  if [[ -n "$upstream_pr" ]] && pr_merged "$upstream_pr"; then
    SKIPPED+=("$name"); echo "Skipped $name: $upstream_pr is merged upstream (the patch can be deleted)"
  elif (cd "$STAGE" && patch -p1 -s -f --dry-run < "$p" >/dev/null 2>&1); then
    (cd "$STAGE" && patch -p1 -s -f --no-backup-if-mismatch < "$p")
    APPLIED+=("$name"); echo "Applied $name"
  elif (cd "$STAGE" && patch -p1 -R -s -f --dry-run < "$p" >/dev/null 2>&1); then
    SKIPPED+=("$name"); echo "Skipped $name: upstream already contains it (the patch can be deleted)"
  else
    fail "$name fits neither the upstream source nor its reverse; port or delete it"
  fi
done
shopt -u nullglob

VERSION="$(sed -n 's:.*<Version>\(.*\)</Version>.*:\1:p' "$STAGE/Directory.Build.props" | head -1)"
{
  echo "upstream=$REPO_URL"
  echo "commit=$COMMIT"
  echo "version=${VERSION:-unknown}"
  for n in "${APPLIED[@]}"; do echo "patch=$n"; done
} > "$STAGE/.source"

if [[ -e "$DEST" ]]; then
  if (( KEEP_BACKUP )); then
    mv -- "$DEST" "$DEST.bak-$(date +%Y%m%d-%H%M%S)"
  else
    rm -rf -- "$DEST"
  fi
fi
mv -- "$STAGE" "$DEST"
echo "LinuxCompat ${VERSION:-unknown} (${COMMIT:0:7}, ${#APPLIED[@]} local patch(es)) installed in $DEST"
exit 0
}
