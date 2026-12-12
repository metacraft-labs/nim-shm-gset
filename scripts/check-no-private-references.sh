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
#   1. A repository name with a project-management or specs suffix (a hyphen
#      followed by the initials of "project management", or by the word
#      "specs") -- the naming scheme of the organisation's private planning
#      repositories, current and retired.
#   2. A dated issue-record path, `issues/YYYY-MM-DD-...`.
#   3. A milestone or status plan file: an Org file whose name ends in
#      `milestones` or `status` before the `.org` extension.
#   4. The organisation's private development-guidelines repository.
#   5. A citation of the private design document: the word "design" followed
#      by "spec", "specs", "specification" or "specifications", and a section
#      citation of a spec, that is the word "spec" followed by a section sign
#      and a digit, or by the word "section" and a digit.
#   6. A section citation of a document named by a hyphenated title of
#      capitalised words (the private design documents' file-name style)
#      followed by a section sign and a digit.
#   7. A citation of a private milestone: the word "milestone" followed by a
#      short upper-case id with a number.
#   Such a citation names a document no outside reader can open; say what the
#   section says, in this repository, and cite that instead (README.md
#   "Verification obligations" and "Design background", and the index rules in
#   tests/ac_index_model.nim).
#
# The patterns are deliberately GENERIC: a gate that listed the private
# repositories by name would itself name them in this public tree.
#
# A bare section sign followed by a digit is deliberately NOT refused. Nothing
# in this tree uses one any more, but it is also how public standards are cited
# (a C or POSIX clause, an RFC section), and refusing every such citation would
# push authors to drop precise references to documents an outside reader CAN
# open. Patterns 5 and 6 catch the private form, which always names the
# document.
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
  'design[[:space:]]+spec(ification)?s?([^A-Za-z]|$)'
  'spec[[:space:]]*§[[:space:]]*[0-9]'
  'spec[[:space:]]+section[[:space:]]+[0-9]'
  '[A-Za-z]-[A-Z][A-Za-z]+[[:space:]]*§[[:space:]]*[0-9]'
  'milestone[[:space:]]+[A-Z]{1,4}-?[0-9]'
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
