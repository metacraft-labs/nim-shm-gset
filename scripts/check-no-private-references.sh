#!/usr/bin/env bash
# Public/private boundary gate for nim-shm-gset.
#
# WHY THIS EXISTS. This repository is public. Its comments, docs and tests used
# to cite the private planning repositories it was designed in (their spec
# files, their issue records, their policy documents). Every such citation is a
# dead link for an outside reader and leaks internal planning; the concept has
# to be explained in place instead. This gate makes the next citation a hard
# failure at the first line of both test runners, rather than something a
# periodic sweep finds weeks later.
#
# WHAT IT REFUSES, in any tracked or untracked-but-not-ignored file (this one
# included):
#   1. A repository name ending in `-pm` or `-specs` -- the naming scheme of the
#      organisation's private planning repositories, current and retired.
#   2. A dated issue-record path, `issues/YYYY-MM-DD-...`.
#   3. A milestone or status plan file: an Org file whose name ends in
#      `milestones` or `status` before the `.org` extension.
#   4. The organisation's private development-guidelines repository.
#
# The patterns are deliberately GENERIC: a gate that listed the private
# repositories by name would itself name them in this public tree.
#
# Usage: check-no-private-references.sh [<checkout>]   (default: this repo)
set -euo pipefail

root="${1:-$(dirname "${BASH_SOURCE[0]}")/..}"
root="$(cd "$root" && pwd -P)"

# Refuse to pass vacuously. `git grep` run in a directory that is not the top of
# its own repository searches the ENCLOSING repository instead, under that
# repository's ignore rules, and can print OK having searched nothing.
top="$(git -C "$root" rev-parse --show-toplevel 2>/dev/null || true)"
if [ -z "$top" ] || [ "$(cd "$top" && pwd -P)" != "$root" ]; then
  echo "check-no-private-references: $root is not the top of a git checkout" >&2
  exit 2
fi
if [ -z "$(git -C "$root" ls-files | head -n 1)" ]; then
  echo "check-no-private-references: $root tracks no files; nothing to check" >&2
  exit 2
fi

# Each pattern is written so that it does not match its own spelling here.
patterns=(
  '[A-Za-z0-9_]-(pm|specs)([^A-Za-z0-9_]|$)'
  'issues/20[0-9]{2}-[0-9]{2}-[0-9]{2}-'
  '[A-Za-z0-9_-]\.(milestones|status)\.org'
  '[A-Za-z]-dev-guideline[s]'
)

args=()
for p in "${patterns[@]}"; do args+=(-e "$p"); done

# --untracked: a file not yet added is about to be, and must be refused too.
status=0
hits="$(git -C "$root" grep --untracked -n -I -i -E "${args[@]}")" || status=$?
case "$status" in
  0)
    echo "check-no-private-references: this public repository cites private" >&2
    echo "planning repositories. Explain the concept in place instead:" >&2
    printf '%s\n' "$hits" >&2
    exit 1 ;;
  1) echo "check-no-private-references: OK" ;;  # git grep: no match
  *)
    echo "check-no-private-references: git grep failed (exit $status)" >&2
    exit "$status" ;;
esac
