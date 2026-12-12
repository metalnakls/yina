#!/bin/bash
# Publish the download page and Sparkle feed together, preserving prior files.
# Usage: other/publish_appcast.sh [--dry-run] <appcast.xml> <archive-dir> [remote]
set -euo pipefail
DRY_RUN=0
if [ "${1:-}" = --dry-run ]; then DRY_RUN=1; shift; fi
if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
  echo "usage: $0 [--dry-run] <appcast.xml> <archive-dir> [remote]" >&2
  exit 64
fi
APPCAST="$1"
ARCHIVE_DIR="$(cd "$2" && pwd)"
REMOTE="${3:-yina}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/even-git-time.sh"
APPCAST="$(cd "$(dirname "$APPCAST")" && pwd)/$(basename "$APPCAST")"
test -f "$APPCAST"
test -d "$ARCHIVE_DIR"
cd "$REPO_DIR"
# Use a private index rooted in the existing Pages tree. Do not check out
# another branch, touch the user's index, or discard unrelated site files.
if [ "$DRY_RUN" -eq 0 ]; then git fetch "$REMOTE" gh-pages; fi
BASE="$(git rev-parse --verify "refs/remotes/$REMOTE/gh-pages^{commit}")"
PUBLISH_ROOT="$(mktemp -d "$ARCHIVE_DIR/.pages.XXXXXX")"
cleanup() {
  rm -rf -- "$PUBLISH_ROOT"
}
trap cleanup EXIT
tmutil addexclusion "$PUBLISH_ROOT"
tmutil isexcluded "$PUBLISH_ROOT" | grep -q '^\[Excluded\]'
export GIT_INDEX_FILE="$PUBLISH_ROOT/index"
if [ "$DRY_RUN" -eq 1 ]; then
  # Discard rehearsal objects with the index instead of leaving them in .git.
  OBJECTS="$(git rev-parse --path-format=absolute --git-path objects)"
  export GIT_ALTERNATE_OBJECT_DIRECTORIES="$OBJECTS${GIT_ALTERNATE_OBJECT_DIRECTORIES:+:$GIT_ALTERNATE_OBJECT_DIRECTORIES}"
  export GIT_OBJECT_DIRECTORY="$PUBLISH_ROOT/objects"
  mkdir "$GIT_OBJECT_DIRECTORY"
fi
git read-tree "$BASE"
stage_page() {
  local blob
  blob="$(git hash-object -w -- "$1")"
  git update-index --add --cacheinfo 100644 "$blob" "$2"
}
stage_page site/index.html index.html
stage_page site/favicon.png favicon.png
stage_page .github/workflows/pages.yml .github/workflows/pages.yml
stage_page "$APPCAST" appcast.xml
stage_page "$APPCAST" appcast-beta.xml
if ! git ls-files --error-unmatch .nojekyll >/dev/null 2>&1; then stage_page /dev/null .nojekyll; fi
git diff --cached --check "$BASE"
git diff --cached --name-status "$BASE"
TREE="$(git write-tree)"
unset GIT_INDEX_FILE
if [ "$DRY_RUN" -eq 1 ] || [ "$TREE" = "$(git rev-parse "$BASE^{tree}")" ]; then exit 0; fi

SIGN="$(git config --type=bool --default=false commit.gpgSign)"
COMMIT_DATE="$(next_even_git_timestamp)"
export GIT_AUTHOR_DATE="$COMMIT_DATE" GIT_COMMITTER_DATE="$COMMIT_DATE"
if [ "$SIGN" = true ]; then
  COMMIT="$(git commit-tree -S "$TREE" -p "$BASE" -m pages)"
  git verify-commit "$COMMIT"
else
  COMMIT="$(git commit-tree "$TREE" -p "$BASE" -m pages)"
fi
EPOCH="${COMMIT_DATE%% *}"
test "$(git show -s --format='%at %ct' "$COMMIT")" = "$EPOCH $EPOCH"
git show -s --format='%h %s %aI %cI' "$COMMIT"
wait_for_even_git_minute
git push "$REMOTE" "$COMMIT:refs/heads/gh-pages"
