#!/usr/bin/env bash
# Checks that every asset that belongs in Git LFS is stored there. Rule: "Use
# Git LFS for large or regenerated binary assets" (any-tech.md, Repository).
# Decision 0034 sets what belongs in LFS:
#
#   1. Every file .gitattributes sends to LFS (filter=lfs) is stored as an LFS
#      pointer. A commit made where git-lfs isn't set up stores the whole file.
#   2. Every binary file of LFS_MAX_BINARY_KB KiB or more (default 512) is
#      stored as an LFS pointer. Small binaries such as the app icon stay in Git.
#   3. Every LFS pointer has filter=lfs in .gitattributes. Without it a
#      checkout shows the pointer's text in place of the file.
#
# It reads the blobs in the index, which in CI is the commit checked out, so it
# needs neither git-lfs nor the LFS files themselves (no `lfs: true` checkout).
#
# Usage: check-lfs.sh [folder in the repo]   (default: the current folder).
# Exits 0 when every file passes, 1 when any fails, 2 when it can't run.

set -euo pipefail

DIR=${1:-.}
ROOT=$(git -C "$DIR" rev-parse --show-toplevel 2>/dev/null) \
  || { echo "check-lfs: $DIR isn't in a git checkout" >&2; exit 2; }
cd "$ROOT"

MAX_KB=${LFS_MAX_BINARY_KB:-512}
case "$MAX_KB" in
  '' | *[!0-9]*) echo "check-lfs: LFS_MAX_BINARY_KB must be a whole number of KiB, not '$MAX_KB'" >&2; exit 2 ;;
esac
MAX_BYTES=$((MAX_KB * 1024))
POINTER_HEADER='version https://git-lfs.github.com/spec/v1'
EMPTY_TREE=$(git hash-object -t tree /dev/null)

declare -A blob size lfs_attr binary
paths=()

# Regular files in the index, with their blobs. Symlinks and submodules aren't assets.
while IFS= read -r -d '' rec; do
  meta=${rec%%$'\t'*}
  path=${rec#*$'\t'}
  read -r mode sha _ <<<"$meta"
  [ "$mode" = 100644 ] || [ "$mode" = 100755 ] || continue
  blob[$path]=$sha
  paths+=("$path")
done < <(git ls-files -s -z)

[ "${#paths[@]}" -gt 0 ] || { echo "ok: no files to check"; exit 0; }

# Blob sizes, in the same order as paths.
i=0
while read -r _ bytes; do
  size[${paths[$i]}]=$bytes
  i=$((i + 1))
done < <(for p in "${paths[@]}"; do printf '%s\n' "${blob[$p]}"; done \
  | git cat-file --batch-check='%(objectname) %(objectsize)')

# The filter attribute, from the .gitattributes in the index.
while IFS= read -r -d '' path && IFS= read -r -d '' _ && IFS= read -r -d '' value; do
  [ "$value" = lfs ] && lfs_attr[$path]=1
done < <(printf '%s\0' "${paths[@]}" | git check-attr --cached -z --stdin filter)

# Git's own binary test, the one `git diff` uses: numstat shows "-" for binary files.
while IFS= read -r -d '' rec; do
  case "$rec" in
    -$'\t'-$'\t'*) binary[${rec#-$'\t'-$'\t'}]=1 ;;
  esac
done < <(git diff --cached --numstat -z --no-renames "$EMPTY_TREE")

is_pointer() {
  local sha=$1 bytes=$2 first
  # The LFS spec caps a pointer at 1024 bytes.
  [ "$bytes" -lt 1024 ] || return 1
  first=$(git cat-file blob "$sha" | head -n 1)
  [ "$first" = "$POINTER_HEADER" ]
}

FAILED=0
POINTERS=0
for path in "${paths[@]}"; do
  sha=${blob[$path]}
  bytes=${size[$path]}
  pointer=0
  # Pointers are small text files, so only those can be one.
  if [ -z "${binary[$path]:-}" ] && is_pointer "$sha" "$bytes"; then
    pointer=1
    POINTERS=$((POINTERS + 1))
  fi

  if [ -n "${lfs_attr[$path]:-}" ] && [ "$pointer" = 0 ]; then
    echo "FAIL: $path: .gitattributes sends it to LFS, but Git stores the whole file ($bytes bytes)."
    echo "      Run 'git lfs install', then 'git rm --cached \"$path\" && git add \"$path\"'."
    FAILED=1
  elif [ -n "${binary[$path]:-}" ] && [ "$bytes" -ge "$MAX_BYTES" ]; then
    echo "FAIL: $path: a binary file of $((bytes / 1024)) KiB, at or over $MAX_KB KiB, isn't in LFS."
    echo "      Run 'git lfs track \"<pattern>\"' for its kind of file, then 'git rm --cached \"$path\" && git add .gitattributes \"$path\"'."
    FAILED=1
  elif [ "$pointer" = 1 ] && [ -z "${lfs_attr[$path]:-}" ]; then
    echo "FAIL: $path: an LFS pointer with no filter=lfs in .gitattributes, so a checkout shows the pointer, not the file."
    echo "      Add a 'git lfs track' pattern that covers it."
    FAILED=1
  fi
done

[ "$FAILED" = 0 ] && echo "ok: ${#paths[@]} files, $POINTERS in LFS, no binary of $MAX_KB KiB or more outside it"
exit "$FAILED"
