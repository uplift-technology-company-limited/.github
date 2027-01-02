#!/usr/bin/env bash
# Tests for bump.sh. Offline: every case runs in a throw-away git repository with
# no remote, so the script's `git fetch ... || true` fails and is ignored.
#
#   bash .github/actions/uplift-version-bump/bump.test.sh
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/bump.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

# The inline logic as it was before bump.sh existed, for the equivalence cases.
BASELINE=7d45fc8
OLD="$TMP/old.sh"
git -C "$HERE" show "$BASELINE:.github/actions/uplift-version-bump/action.yml" 2>/dev/null \
  | sed -n '/^      run: |$/,$p' | sed '1d; s/^        //' > "$OLD"

PASS=0
FAIL=0
N=0

check() { # name expected actual
  if [ "$2" = "$3" ]; then
    PASS=$((PASS + 1)); echo "ok   - $1"
  else
    FAIL=$((FAIL + 1)); echo "FAIL - $1: expected '$2', got '$3'"
  fi
}

new_repo() {
  N=$((N + 1))
  REPO="$TMP/repo$N"
  git init -q "$REPO"
  commit "init"
}
commit() { git -C "$REPO" commit -q --allow-empty -m "$1"; }
tag() { git -C "$REPO" tag "$@"; }

# run <script> <tier> [VAR=value...] -> sets RC, OUT (output file), TAG
run() {
  local script=$1 tier=$2
  shift 2
  OUT="$TMP/out"
  : > "$OUT"
  (cd "$REPO" && env BUMP=patch PREFIX=v TIER="$tier" GITHUB_OUTPUT="$OUT" \
    GITHUB_RUN_NUMBER=41 GITHUB_RUN_ATTEMPT=1 "$@" bash "$script") > "$TMP/log" 2>&1
  RC=$?
  TAG=$(sed -n 's/^tag=//p' "$OUT")
}
field() { sed -n "s/^$1=//p" "$OUT"; }

# expect <name> <tier> <tag> [VAR=value...]
expect() {
  local name=$1 tier=$2 want=$3
  shift 3
  run "$SCRIPT" "$tier" "$@"
  check "$name" "0 $want" "$RC $TAG"
}

new_repo
expect "no tags: prod" "" v0.0.1
expect "no tags: dev" dev v0.0.1-dev.41

new_repo; tag v0.3.12; commit "fix: x"
expect "v0.3.12: prod" "" v0.3.13
check "version output" 0.3.13 "$(field version)"
check "previous output" v0.3.12 "$(field previous)"
expect "v0.3.12: dev run 41" dev v0.3.13-dev.41
check "dev version output" 0.3.13-dev.41 "$(field version)"
check "dev previous output" v0.3.12 "$(field previous)"
expect "v0.3.12: uat" uat v0.3.13-uat.7 GITHUB_RUN_NUMBER=7
expect "empty run number becomes 0" dev v0.3.13-dev.0 GITHUB_RUN_NUMBER=

tag v0.3.13-dev.40
expect "dev tag does not move prod (empty tier)" "" v0.3.13
expect "dev tag does not move prod (tier=prod)" prod v0.3.13
tag v0.3.13-uat.3; tag v0.4.0-dev.1
expect "higher prerelease does not move prod" "" v0.3.13

tag v0.3.13-dev.41
expect "dev tag collision appends attempt" dev v0.3.13-dev.41.1
expect "dev tag collision on re-run" dev v0.3.13-dev.41.2 GITHUB_RUN_ATTEMPT=2
tag v0.3.13-dev.41.2; tag v0.3.13-dev.41.3
expect "collision walks forward until free" dev v0.3.13-dev.41.4 GITHUB_RUN_ATTEMPT=2

new_repo; tag v0.3.12; commit "feat: y [minor]"
expect "[minor] marker: prod" "" v0.4.0
expect "[minor] marker: dev" dev v0.4.0-dev.41
tag v0.4.0-dev.40; commit "chore: z"
expect "[minor] before a dev tag still applies" dev v0.4.0-dev.41

new_repo; tag v0.0.99; commit "fix: x"
expect "cap: v0.0.99 prod" "" v0.1.0
expect "cap: v0.0.99 dev" dev v0.1.0-dev.41

new_repo; tag v0.99.99; commit "fix: x"
expect "cap: v0.99.99 prod" "" v1.0.0
expect "cap: v0.99.99 dev" dev v1.0.0-dev.41

new_repo; tag v1.2.3+build; commit "fix: x"
expect "+meta tag still counts: prod" "" v1.2.4
expect "+meta tag still counts: dev" dev v1.2.4-dev.41

# Dev used to create un-suffixed tags on its own commits; those stay releases.
new_repo; tag v0.3.13
git -C "$REPO" checkout -q -b devline; commit "dev work"; tag v0.3.14
git -C "$REPO" checkout -q -; commit "prod work"
expect "old un-suffixed dev tag still counts as a release" "" v0.3.15

for bad in Dev 'dev-1' 'dev.1' 'a b' '../x'; do
  new_repo
  run "$SCRIPT" "$bad"
  check "bad tier '$bad' fails without output" "1 " "$RC $(cat "$OUT")"
done

# Release-only tag sets: empty and prod tier must match the old logic exactly.
same() { # name message tags...
  local name=$1 msg=$2 t tier old
  shift 2
  new_repo
  for t in "$@"; do commit "c $t"; tag "$t"; done
  commit "$msg"
  run "$OLD" ""
  old="$RC $(cat "$OUT")"
  for tier in "" prod; do
    run "$SCRIPT" "$tier"
    check "same as old logic: $name (tier='$tier')" "$old" "$RC $(cat "$OUT")"
  done
}
if [ -s "$OLD" ]; then
  same "no tags" "fix: a"
  same "patch" "fix: a" v0.3.12
  same "minor marker" "feat: a [minor]" v0.3.12
  same "major marker" "[major] drop api" v0.3.12
  same "marker mentioned only" "docs: [minor]/[major] raises it" v0.3.12
  same "cap patch" "fix: a" v0.0.99
  same "cap minor" "fix: a" v0.99.99
  same "past cap" "fix: a" v0.0.104
  same "build metadata" "fix: a" v1.2.3+45
  same "many tags" "fix: a" v0.9.0 v0.10.0 v0.10.1
else
  echo "skip - old-logic comparison: commit $BASELINE not available (shallow clone?)"
fi

# docker-deploy.yml flags the GitHub Release as prerelease from the tag alone.
# Run the workflow's own lines, so the test cannot drift from what ships.
SNIPPET=$(sed -n '/^ *prerelease=false$/,/^ *payload=/{/payload=/!p;}' "$HERE/../../workflows/docker-deploy.yml")
release_flag() { TAG=$1 bash -ec "$SNIPPET"$'\n''echo "$prerelease"'; }
for t in v1.2.3 uplift-v1.5.2 api-v0.1.1 console-v0.1.1 my-app-v2.0.0 v1.2.3+build-7 uplift-v1.5.2+b-1; do
  check "release '$t' is not a prerelease" false "$(release_flag "$t")"
done
for t in v0.3.13-dev.41 v0.3.13-uat.5.2 uplift-v1.5.3-dev.4 api-v0.1.2-uat.9 v2.0.0-rc-1 v1.2.3-dev.1+b-7; do
  check "release '$t' is a prerelease" true "$(release_flag "$t")"
done

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]
