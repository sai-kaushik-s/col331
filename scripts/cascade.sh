#!/usr/bin/env bash
# Merge each part branch (pNN-*) forward into the next one, oldest first.
#
#   scripts/cascade.sh [start-branch]
#
# For every consecutive pair (pN-1, pN), if pN-1 has commits that pN lacks,
# merge pN-1 into pN, then build pN with `make` to check it.
# Stops at the first conflict or build failure.
# Pushes all branches it merged in one atomic push (set NO_PUSH=1 to skip).
# On a conflict, the branches merged before it are still pushed.
# On a build failure, nothing is pushed.
# All work happens in a temporary worktree; your checkout is not touched.
#
# Env: REMOTE (default origin), NO_PUSH=1, SKIP_BUILD=1,
#      CREATE_ISSUES=1 (open a GitHub issue via `gh` when it stops)
set -uo pipefail

REMOTE=${REMOTE:-origin}
START=${1:-}

say_stop() { # title body
  echo "::error::$1"
  echo "$2"
  if [ "${CREATE_ISSUES:-0}" = 1 ] && command -v gh >/dev/null; then
    # Don't open a duplicate while the same problem is still open.
    if gh issue list --state open --limit 100 --json title --jq '.[].title' | grep -qxF "$1"; then
      echo "issue already open: $1"
    else
      gh issue create --title "$1" --body "$2" || true
    fi
  fi
}

git fetch -q "$REMOTE" || { echo "fetch from $REMOTE failed"; exit 1; }
mapfile -t BS < <(git for-each-ref --format='%(refname:lstrip=3)' "refs/remotes/$REMOTE/" \
                   | grep -E '^p[0-9]+-' | sort)
[ ${#BS[@]} -gt 1 ] || { echo "no part branches found on $REMOTE"; exit 1; }
if [ -n "$START" ] && ! printf '%s\n' "${BS[@]}" | grep -qx "$START"; then
  echo "unknown start branch: $START"; exit 1
fi

WT=$(mktemp -d)
LOG=$(mktemp)
cleanup() { git worktree remove --force "$WT" >/dev/null 2>&1; rm -rf "$WT" "$LOG"; }
trap cleanup EXIT
git worktree add -q --detach "$WT" "$REMOTE/${BS[0]}" || exit 1

changed=()
status=0
go=0; [ -z "$START" ] && go=1
for ((i=1; i<${#BS[@]}; i++)); do
  a=${BS[i-1]}; b=${BS[i]}
  [ "$a" = "$START" ] && go=1
  [ $go = 1 ] || continue
  # $a may have been merged into in this run; use the local ref then.
  ra="$REMOTE/$a"; git show-ref -q --verify "refs/cascade/$a" && ra="refs/cascade/$a"
  git merge-base --is-ancestor "$ra" "$REMOTE/$b" && continue

  echo "==> merging $a into $b"
  git -C "$WT" checkout -q --detach "$REMOTE/$b" || { status=1; break; }
  if ! git -C "$WT" merge -q --no-edit -m "Merge branch '$a' into $b" "$ra"; then
    git -C "$WT" merge --abort
    say_stop "Cascade conflict: $a -> $b" \
"Merging \`$a\` into \`$b\` has conflicts, so the cascade stopped there.
Branches merged and pushed before this point: ${changed[*]:-none}

To fix:
\`\`\`
git switch $b && git pull && git merge $REMOTE/$a   # resolve, commit
git push $REMOTE $b
\`\`\`
then re-run the cascade."
    status=1; break
  fi
  if [ "${SKIP_BUILD:-0}" != 1 ]; then
    if ! make -s -C "$WT" >"$LOG" 2>&1; then
      tail -30 "$LOG"
      say_stop "Cascade build failed on $b" "After merging \`$a\` into \`$b\`, \`make\` failed. Nothing from this run was pushed."
      git for-each-ref --format='%(refname)' refs/cascade/ | xargs -r -n1 git update-ref -d
      exit 1
    fi
    git -C "$WT" clean -qfdx
  fi
  git update-ref "refs/cascade/$b" "$(git -C "$WT" rev-parse HEAD)"
  changed+=("$b")
done

refspecs=(); for b in "${changed[@]}"; do refspecs+=("refs/cascade/$b:refs/heads/$b"); done
if [ ${#changed[@]} -eq 0 ]; then
  [ $status = 0 ] && echo "nothing to merge" || echo "nothing pushed"
elif [ "${NO_PUSH:-0}" = 1 ]; then
  echo "merged, not pushed (see refs/cascade/*): ${changed[*]}"
else
  if git push --atomic "$REMOTE" "${refspecs[@]}"; then echo "pushed: ${changed[*]}"; else status=1; fi
fi
[ "${NO_PUSH:-0}" = 1 ] || git for-each-ref --format='%(refname)' refs/cascade/ | xargs -r -n1 git update-ref -d

# If the whole chain is now linked, close any cascade issues left open.
if [ $status = 0 ] && [ "${NO_PUSH:-0}" != 1 ] && [ "${CREATE_ISSUES:-0}" = 1 ] && command -v gh >/dev/null; then
  git fetch -q "$REMOTE"
  linked=1
  for ((i=1; i<${#BS[@]}; i++)); do
    git merge-base --is-ancestor "$REMOTE/${BS[i-1]}" "$REMOTE/${BS[i]}" || { linked=0; break; }
  done
  if [ $linked = 1 ]; then
    gh issue list --state open --limit 100 --json number,title \
      --jq '.[] | select(.title | startswith("Cascade conflict:") or startswith("Cascade build failed")) | .number' |
    while read -r n; do
      gh issue close "$n" --comment "Resolved: every part branch now contains the one before it (run ${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-local})." || true
    done
  fi
fi
exit $status
